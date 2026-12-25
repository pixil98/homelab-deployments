# Campaign system design

Worked out from 2026-12-19 to 2026-12-25. Decisions are marked with their
date. This replaces `CAMPAIGN_SERVICE.md`, which described the first
prototype: its campaign-manager (removed 2026-12-25), and the DokuWiki and
mapper builds still deployed. It's in git history.

This is the contract between the pieces of the system:

- **campaign-manager (CM)** is the only thing that writes campaign data.
- **Authentik's scope mappings** read that data and turn it into token claims.
- **mapper, the wiki and CM** read the claims.

CM keeps no database. Its data lives in Authentik groups, behind a storage
interface in CM.

## Concepts

- **Campaign**: an organizing drive. CM generates its ID. It also has a
  display name.
- **Roles**: officer and member, held per campaign. Only CM knows about
  roles.
- **Permissions**: read, write and manage, held per campaign. These are what
  apps see.
- **Admin**: global, and separate from campaign permissions. Each app decides
  what being an admin lets you do.

## Role table

The table lives in CM's code:

| Role    | Permissions         |
|---------|---------------------|
| officer | read, write, manage |
| member  | read, write         |

A retired campaign grants no permissions, whatever the role.

To change the table, you change the code and deploy. CM's cleanup pass then
rewrites the affected groups (see below).

What each permission means is up to each app:

| Permission | mapper (its call) | wiki | CM |
|---|---|---|---|
| read   | view the map | view the campaign's space | |
| write  | edit the map | edit, comment on and delete pages in the space (exact XWiki rights settled in the trial) | |
| manage | probably nothing | | add and remove members, change roles |

| Admin in | Means |
|---|---|
| CM     | create and retire campaigns, and manage members of every campaign |
| wiki   | admin rights on the shared handbook space only, not wiki-wide (decided 2026-12-25). Wiki-wide admin overrides every space's rights, so admins see a campaign's space only by holding a role in it. See [Emergency access](#emergency-access). |
| mapper | mapper's call |

## Authentik objects

### Groups

| Group | Made by | Parent | What it's for |
|---|---|---|---|
| `campaigns` | blueprint | | Base group. Everyone with any campaign role is under it. Gates access to the apps in Authentik, and to the wiki's shared handbook. |
| `campaigns-admin` | blueprint | `campaigns` | Global admins. Changed by hand in Authentik, never by CM. |
| `campaigns-wiki-emergency` | blueprint | | Wiki-wide XWiki admin, for emergencies. Empty normally. Changed by hand in Authentik, never by CM. |
| `campaigns-<id>` | CM | `campaigns` | The campaign's record. Never has members of its own. |
| `campaigns-<id>-officer`, `campaigns-<id>-member` | CM | `campaigns-<id>` | Role groups. Membership in these is the only record of who is in a campaign. |

Attributes are the record. Names exist because Authentik requires each group
name to be unique, and so people can read them. Nothing parses group names.

### Attributes

All of CM's data sits under one key, `campaign_manager`. That keeps it apart
from anything else stored in attributes. Having that key also marks the group
as one CM owns.

Campaign group:

```json
{"campaign_manager": {"kind": "campaign", "campaign": "k3v9q2xa", "name": "<display name>", "state": "active"}}
```

`state` is `active` or `retired`.

Role group:

```json
{"campaign_manager": {"kind": "role", "campaign": "k3v9q2xa", "role": "officer", "permissions": ["read", "write", "manage"]}}
```

`permissions` is derived. CM computes it from the role table and the
campaign's state. Nothing should edit it by hand.

Admin group (set by a blueprint, not owned by CM):

```json
{"campaign_admin": true}
```

### Campaign IDs

CM generates each ID as 8 random lowercase letters and digits, for example
`k3v9q2xa`. Whoever creates a campaign gives only its display name.

- A campaign's existence is itself sensitive, and the ID appears in group
  names, wiki paths and URLs. A generated ID can't name the employer.
- A generated ID can't produce a group name that collides with a fixed one,
  such as the wiki's admin groups.
- The display name is stored only on the campaign group. It never goes in a
  token.

## Tokens

One blueprint holds two scope mappings. Neither knows what a role is: they
copy the permissions CM wrote.

**`campaigns` scope**, used by mapper and CM:

```json
{"campaigns": {"k3v9q2xa": ["read", "write"]}, "campaign_admin": false}
```

For each group the user is in, directly or through a child group, the mapping
does this:

- If the group's `campaign_manager.kind` is `role`, it adds the group's
  permissions under its campaign.
- It leaves out any campaign that ends up with no permissions.
- It sets `campaign_admin` if any of those groups has `campaign_admin: true`.

**`wiki_groups`**, used by the wiki. It's a flat list of group names built
from the permissions:

- `campaigns`, for the handbook
- `campaigns-<id>-read` and `campaigns-<id>-write`, one per permission held
- `campaigns-admin`, if the user is an admin
- `campaigns-wiki-emergency`, if the user is in that group

XWiki's OIDC plugin turns these into XWiki group memberships. It adds and
removes memberships to match the claim, limited by a regex
(`oidc.groups.mapping.include`) to names starting with `campaigns`. CM never
manages wiki memberships. When CM creates a campaign, it makes the
campaign's wiki space and grants these groups rights on it through XWiki's
REST API: view for `read`, and edit, comment and delete for `write`.

If a mapping fails, Authentik leaves its claim out and issues the token
anyway. Every app has to treat a missing claim as no access.

### Provider settings

| Provider | Access token | Refresh | Notes |
|---|---|---|---|
| mapper | 5 min | yes (`offline_access`) | claims in the ID token and access token |
| wiki | 5 min | yes | XWiki re-reads userinfo on a timer (`oidc.userinforefreshrate`), refreshing its token to do so, and ends the session if the refresh fails |
| campaign-manager | 5 min | yes (`mpr`, device code) | CM checks every request with Authentik's userinfo endpoint, so a change applies at once |

## Removing people

| Action | What CM does | Applies in CM | Applies in wiki | Applies in mapper |
|---|---|---|---|---|
| Remove from campaign | Takes them out of the role group | next request | within the re-check interval | within 5 min, once mapper refreshes tokens |
| Change role | Removes them from the old role group, then adds them to the new one | next request | within the re-check interval | within 5 min |
| Ban | Deactivates the account. Authentik then deletes its sessions and its access, refresh and device tokens itself | next request | at the next re-check, when the refresh fails | within 5 min |

When changing a role, CM removes before it adds. If the add fails, the person
is left with no access rather than too much, and CM reports the failure.

## How CM writes

- CM is the only writer. It only changes groups that have the
  `campaign_manager` key, and it only adds or removes members of those
  groups. It never touches `campaigns` or `campaigns-admin`.
- To create a campaign, it goes in this order: the campaign group, then the
  empty role groups, then the wiki space and its rights, then the template
  pages, then the first officer. Each step finds what exists before creating anything, so the whole
  thing can be rerun. A half-created campaign has no members, so it grants
  nothing.
- Updating a group replaces its whole attributes object. I found no merging
  in Authentik's API code. So CM reads the group, changes its own key and
  writes all the attributes back. Inside one CM process, writes to the same
  campaign happen one at a time.
- CM never deletes a role group that has members. Retiring a campaign sets
  `state: retired`. The cleanup pass then empties the permissions on its role
  groups. Members stay in them (decided 2026-12-25): a cleanup can come
  later, but removed memberships can't be put back.

## Cleanup pass

It runs at startup and every minute.

- For each group with the `campaign_manager` key, it works out what the
  attributes should be under the current code and fixes the group in place if
  they differ.
- It finishes half-created campaigns: missing role groups, missing wiki
  spaces or rights.
- It reports problems it can't safely fix, and deletes nothing:
  - a role group whose campaign group is missing
  - two groups for the same campaign and role
  - people who are members of a campaign group directly
- If a later change alters the structure, the pass recognizes the old
  structure and converts it in place. There's no version field until telling
  them apart gets hard. When we add one, a missing version counts as 0.

## Deployment

- One replica, with the Deployment strategy set to `Recreate`, so an old CM
  and a new one never run at the same time.
- If CM ever runs more replicas, only the pod holding a Kubernetes Lease runs
  the cleanup pass.

## CM's permissions in Authentik

CM's service user gets one role, `campaign-manager`, with:

- **Global permissions:** create groups, view groups and users, and change
  users (to ban people). Banning needs nothing more: when a user is
  deactivated, Authentik deletes their sessions and tokens itself. Later:
  create, view and delete invitations, once invitations are designed.
- **Initial permissions** on the role: when CM creates a group through the
  API, Authentik gives the role view, change, delete, and add and remove
  members on that group alone. So CM never holds member permissions on a
  group it didn't create, such as `campaigns-admin`.
- **A permission check,** bound to creating and changing groups and changing
  users, that applies only to holders of the role. Authentik's permissions
  alone don't stop CM escalating: creating a group checks neither the members
  it's given nor its parent (only that the parent isn't a superuser group),
  and changing users covers their groups. Since members of a child group
  count as members of its parents, CM could otherwise get anyone into any
  non-superuser group. The check lets CM:
  - create groups only under `campaigns` or one of its own campaign groups,
    with only a name, a parent and attributes
  - change only its own groups' names and attributes, and only with PATCH
  - change only `is_active` on users, and only for people: never service
    accounts, superusers, or members of `campaigns-admin` or
    `campaigns-wiki-emergency`

The trial checked all of this on 2026-12-25 with a stand-in for CM (see the
trial results): without the check every escalation worked, and with it each
was refused while everything CM needs still worked.

Two catches:

- **Both are preview features.** The check only runs while Authentik's
  custom permissions flag is on (System > Settings > Flags), which can't be
  set from a blueprint and is turned on by hand. Turning it off, or an
  Authentik upgrade that renames an endpoint, disables the check silently.
  So a check Job that tries each escalation and expects a refusal, like the
  trial's, should run against CM's real account after every Authentik
  upgrade. The real blueprint takes over the trial's endpoints by deleting
  the trial's check first.
- **Each endpoint can be bound to only one check.** Anything else that needs
  a check on the same endpoints has to share CM's.

## Service-to-service authentication

Rules:

- Every request between services carries a credential the receiver checks.
  Nothing is trusted because of where it comes from on the network. Health
  checks are the only exception.
- Prefer short-lived credentials that renew themselves over stored secrets.
- When a service acts for a person, it forwards that person's token instead
  of using its own power.

How a service gets a credential: Kubernetes gives each pod a short-lived
service account token that renews itself. The pod sends it to Authentik's
token endpoint (`client_credentials` with a JWT client assertion). Authentik
checks it against the cluster's service account issuer, which is configured
as an OAuth source, and returns an access token for the provider of the
service being called. Authentik policies decide which service account may get
a token for which provider. The receiver checks the token like any user
token: signature, issuer, audience and caller. No service stores a secret
for calling another.

| Caller → receiver | Credential |
|---|---|
| `mpr` → CM | the person's own access token |
| CM → Authentik API | an Authentik token from CM's service account token, with the `goauthentik.io/api` scope. Works: the trial called the API this way, and the account Authentik generates took an object permission from a blueprint. |
| CM → XWiki REST API | **Through a token gateway in XWiki's pod** ([pixil98/token-gateway](https://github.com/pixil98/token-gateway); decided 2026-12-25, trial-checked the same day). CM swaps its service account token for an Authentik token, as for every other call, and sends it to the gateway. The gateway checks it (RS256 from Authentik's keys, issuer, audience of the m2m provider, expiry, subject), copies the claims into a token marked `typ: at+jwt` that it signs with an in-memory ES256 key, and passes the request on to XWiki over loopback. XWiki trusts the gateway's key from `http://127.0.0.1:8082/jwks`. No stored credential, and the failed-login lockout doesn't apply to token logins. The gateway goes away once Authentik sends `at+jwt`. Fallback if it ever fails: a stored password for CM's own XWiki account (also trial-checked). |
| mapper, XWiki → Authentik (login, refresh) | the app's client secret, over HTTPS |
| mapper → CM (once something needs campaign display names) | the person's own access token |

### What a service's token can do

The caller doesn't choose its permissions. Its request picks only which
service the token is for and which scopes it wants; Authentik decides the
rest from who the caller is.

1. **Which service.** The request's `client_id` names the target service's
   provider, and the token's `aud` is that provider. A policy on the
   provider's application decides which service accounts may get a token for
   it at all, by pinning the assertion's issuer, subject and audience.
2. **Which scopes.** Authentik drops any requested scope the provider has no
   mapping for. The policy also sees the requested scopes (`oauth_scopes` in
   its context), so it can refuse a scope like `goauthentik.io/api` to every
   caller but CM.
3. **Which claims.** Scope mappings compute them from the caller's user, the
   same way as for people: services get claims from their Authentik groups.
4. **Authentik's own API.** The `goauthentik.io/api` scope only lets the token
   reach the API. What it can do there is the service user's own Authentik
   permissions, not anything in the token.

The receiving service decides what the claims allow, as it does for people.

### Service users

A token swap runs the source's property mappings to find or create the
caller's Authentik user. Rules:

- **One user per service account.** The source mapping sets the username to
  `<service account>@<namespace>`. Authentik's default,
  `<provider name>-<subject>`, would make one service account a separate
  user, with separate permissions, for each provider it calls. `@` can't
  appear in a Kubernetes name, so two service accounts can't map to the same
  username.
- **Created by a blueprint, not by the first swap.** A user the swap creates
  gets an expiry equal to the Kubernetes token's, and Authentik's cleanup
  task (every 5 minutes) deletes expired generated users, taking their groups
  and permissions with them. A later swap clears the expiry, so the user
  survives only if the service swaps again before cleanup runs. A swap that
  finds an existing user only updates it, so the blueprint creates each
  service user ahead of time, with its groups and permissions. To be found,
  it must be a service account marked generated
  (`goauthentik.io/user/generated: true`) under the mapped username.
- **The swap rewrites the user's name, path, email and attributes** from the
  source mapping each time. It doesn't touch groups. The blueprint should set
  the same values, so the two don't undo each other.

### Risk with password logins: lockout

This only matters for the stored-password fallback and for the superadmin.
With the token gateway, CM's account has no password, and XWiki handles
bearer tokens before any password login.

XWiki counts failed logins per username. Once a login fails 3 times within
5 minutes, XWiki refuses it, even with the right password, until XWiki
restarts or an admin resets it. The count is kept in memory and doesn't time
out (XWiki 18.10.1 source; the trial locked itself out this way). Usernames
are visible to guests, so anyone who can reach XWiki's password login can
lock out an account that uses one. Options, none tried yet:

- Accept password logins only from inside the cluster: the public ingress
  drops the `Authorization` header and blocks XWiki's local login form.
- Turn XWiki's failed-login protection off. That's only safe together with
  the first option.
- Watch for the lockout: XWiki logs each failure.

Encrypting traffic between pods inside the cluster is a platform question for
later. It depends on the network plugin in flux-core.

## Emergency access

For the wiki, in two tiers:

1. **Authentik works:** an admin adds themselves to `campaigns-wiki-emergency`
   in Authentik. The `wiki_groups` claim carries it, and XWiki grants that
   group wiki-wide admin. It applies at their next login, or within the
   re-check interval if they're logged in. Authentik's event log records the
   membership change. They remove themselves afterwards.
2. **Authentik is down:** XWiki's superadmin account. Using it needs cluster
   access, to set its password and allow password login, so it's audited
   through the deployments repo. How production handles the superadmin is
   still open (see the trial's README).

The trial runs the same mechanism with `xwtrial-admin`. A service user got
admin rights through a group from its token; a person getting them at a
browser login is the trial's manual check 1.

## Decided (2026-12-25)

1. A retired campaign's members stay in its role groups, with no
   permissions.
2. Admins get admin rights on the handbook space only, plus emergency access
   above.
3. Mapper starts with campaign IDs only. Display names will be needed
   somewhere eventually; the likely way is a small CM endpoint that returns
   names for just the campaigns the caller belongs to. CM is command-line
   only today, so that's new work.
4. Admins can create campaigns and manage the members of every campaign.
5. `campaign_admin` counts members of child groups of `campaigns-admin`,
   the way Authentik groups normally inherit. It's the least work, and the
   permission check stops CM from creating such child groups. Easy to
   change later.

## Not covered here

- **Invitations and sign-up.** Invitations will name a campaign and a role,
  not group names.
- **Mapper's side:** reading the claims, refreshing tokens, and closing live
  connections when someone loses access.

## To verify before building

- The exact names of the token and invitation permissions listed above.
- That Authentik refuses a token refresh for a deactivated user.
- The query syntax for finding groups by attribute. The groups API has a
  query language that can search attributes, but I haven't tried it. It isn't
  required: CM can list all groups and filter them itself.
- Trial checks 1 to 3, which need a browser login (see the trial results).
- Which XWiki setting gives token and login users readable names (see the
  trial results).

## Already verified

Checked against Authentik's source (main and the version-2026.11 branch).
ugre runs Authentik 2026.11.1.

- Group names are unique.
- Group attributes are free-form JSON.
- The API has calls to add and remove a single member, and Authentik can
  grant the add permission for a single group.
- A token refresh runs the scope mappings again.
- The access token is a signed JWT that carries the claims.
- A failing mapping leaves its claim out of the token.
- Deactivating a user deletes their sessions and their access, refresh and
  device tokens (signal handlers in `authentik/core/signals.py` and
  `authentik/providers/oauth2/signals.py`).
- The token APIs only ever show the caller its own tokens, unless it's a
  superuser, so CM couldn't delete someone's tokens itself even with the
  permissions. Deactivation is the only way it bans.
- An OAuth source holding a Kubernetes service account issuer's JWKS works as
  a federation source for `client_credentials`. Authentik checks only the
  assertion's signature and expiry; an expression policy on the application
  pins the issuer, subject and audience, and refuses a token minted for
  another audience (trial).
- The account Authentik generates from a service account token can call
  Authentik's API with a `goauthentik.io/api` token, and a blueprint can give
  it an object permission on one group. It then sees that group and nothing
  else (trial).
- For `client_credentials`, Authentik narrows the requested scopes to the
  ones the provider has mappings for, and passes them to the application's
  policies as `oauth_scopes` (2026.11.1 source).
- A token swap finds its user among generated service accounts by username,
  creating it if missing. Only a newly created user gets an expiry, set to
  the assertion's `exp`; an update replaces the attributes, which clears it.
  The cleanup task deletes generated users past their expiry every 5 minutes
  (2026.11.1 source). On ugre, the trial's first user had no expiry left after
  its later swaps.
- A service user created by a blueprint survives token swaps and the cleanup
  with its ID and groups, and its token's claims come from those groups. A
  user created by a single swap got an expiry 10 minutes out, the Kubernetes
  token's life, and was gone by the first cleanup after it (trial, service
  user check).
- A source mapping can set the swapped user's username: the trial's users are
  `<service account>@<namespace>` (trial).
- With OIDC as XWiki's login method, a local XWiki account in a group with
  wiki admin can do CM's calls over basic auth: make a space, set its rights,
  make a group page, and delete them all. An ordinary account is refused each
  of those, and can't read a campaign space it isn't in (trial, account check,
  2026-12-25).
- Through the token gateway, a service's Authentik token works on XWiki's
  REST API: it wrote a page, and read a campaign space through the admin
  rights its token's group carries. XWiki still refuses Authentik's token
  sent directly, and the gateway refuses a missing, malformed or altered
  token without passing it on. Checked with the gateway built from source and
  again with its published image (trial, m2m check, 2026-12-25).
- After only the token gateway restarted, with a new key, XWiki fetched the
  key and accepted the gateway's tokens without restarting itself (trial,
  2026-12-25).
- Initial permissions give CM's role member permissions on just the groups
  it creates, and a permission check bound to the group and user endpoints
  stops every escalation the trial tried (trial, permissions check,
  2026-12-25).
- XWiki's standard flavor lets every logged-in user edit any space that has
  no rights of its own (`XWikiAllGroup` has edit on the whole wiki). Campaign
  spaces are safe because their own rights shut everyone else out, but the
  shared handbook and anything else without rights would be editable by
  everyone. Production needs its own global rights (trial).

## XWiki trial results (2026-12-20 to 2026-12-25)

XWiki 18.10.1 with OIDC plugin 2.32.0, on CNPG PostgreSQL 18, in the
`xwiki-trial` namespace on ugre. Deployed through the `ugre` branch.

| # | Check | Result |
|---|---|---|
| 1 | Login and groups follow the claim | Waiting on a browser login. The login redirect is correct: Authentik, PKCE, the right scopes and callback. |
| 2 | Removal mid-session | Waiting on a browser login |
| 3 | Ban ends the session | Waiting on a browser login |
| 4 | Space rights through REST | Works for writing: groups, a wiki-wide admin grant and the `TrialC1` space rights were all made through REST. A guest is sent to log in when opening `TrialC1`. Whether members get exactly view or edit waits on check 1. |
| 5 | Service account token → Authentik token → XWiki | **Works through the token gateway** (2026-12-25). The token swap works and the token carries `wiki_groups: ["xwtrial-service"]`. Sent directly, XWiki answers `invalid_token`; see below. |
| 6 | The same token on Authentik's API | Works, including an object permission given to the generated account. |
| 7 | Config only in files | Works. Nothing was set in XWiki's UI. Authentication, OIDC and the flavor install all come from `xwiki.properties` and `xwiki.cfg`. Groups and rights are wiki data, made through REST. |
| 8 | Resources | About 1.9 GiB in use soon after a start with `-Xmx1536m`, about 2.3 GiB while installing the flavor. A restart takes about 2 minutes to Ready. The first start adds about 7 minutes for the flavor install. CPU stayed at 0.35 to 0.7 cores for at least 10 minutes after a start; I haven't looked into why. |

**Why XWiki refuses Authentik's tokens directly.** XWiki's external token
validator only accepts a JWT whose header has `typ: at+jwt` (RFC 9068). It's
hard-coded, with no setting, and RFC 9068 makes the check a must. Authentik's
access tokens have `typ: JWT`: `to_access_token` calls `provider.encode()`
without a type, and PyJWT's default is `JWT`. We commented with our case on
Authentik issue #22070 (2026-12-20) and built the token gateway, which
re-signs the claims as `at+jwt`. Through it, XWiki's other checks pass, so the
type was the only problem. `TODO.md` tracks removing the gateway once
Authentik sends `at+jwt`.

**Other things the trial found:**

- XWiki refuses form-encoded REST POSTs without a CSRF form token. XML bodies
  work, so CM's XWiki client should send XML.
- XWiki's non-interactive Distribution Wizard installs nothing unless
  `distribution.defaultUI` names the flavor.
- The OIDC plugin and the libraries it needs that XWiki doesn't ship are 17
  jars. The trial downloads them from XWiki's Maven repository on every
  start, so every restart depends on that repository. Production should bake
  them into an image.
- An Authentik OpenID Connect source has to have its three endpoint URLs set,
  even to null, and PKCE when it has no client secret.
- Blueprint object permissions need the full `app_label.codename` name, unlike
  the example in Authentik's blueprint docs.
- XWiki names a user who logs in with a token `<issuer host>-<subject>`, for
  example `authonioncartographycom-a79d…`, which is unreadable in page
  history and rights. Production should build names from a readable claim.
- The token gateway uses about 5 MiB of memory and almost no CPU.
- The generated account's username defaults to `<provider name>-<subject>`.
  For the trial that was
  `xwiki-trial-m2m-system:serviceaccount:xwiki-trial:m2m-client`. The trial
  now sets it from the source mapping and creates the user in the blueprint;
  see "Service users".

