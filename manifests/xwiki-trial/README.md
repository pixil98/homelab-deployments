# xwiki-trial

A throwaway trial of XWiki as the replacement for DokuWiki. It also tests
machine-to-machine auth through authentik with Kubernetes service account
tokens, and how far a permission check can limit campaign-manager's
authentik permissions. Everything lives in the `xwiki-trial` namespace,
except two blueprint Secrets in `auth`. Delete the whole thing once the trial is written up (see
Teardown).

## What runs

| Piece | File |
|---|---|
| PostgreSQL for XWiki (CNPG, one instance, no backups) | `postgres.yaml` |
| XWiki 18.10.1 on Tomcat, PostgreSQL image | `xwiki_deployment.yaml` |
| The OIDC authenticator plugin, added as jars by an init container | `fetch-oidc.sh`, `oidc-pom.xml` |
| XWiki's config, built from the image's own files plus our keys | `prepare.sh`, `xwiki.properties`, `xwiki.cfg` |
| authentik: test groups, the wiki provider, a machine-to-machine provider, and ugre's service account issuer as a source | `authentik_blueprint.yaml` |
| Generated passwords, kept only in the cluster: the superadmin's and the account check's two accounts | `passwords_job.yaml`, `generate-passwords.sh` |
| Bootstrap: test groups and accounts in XWiki, and admin rights for the service group | `bootstrap_job.yaml`, `bootstrap.sh` |
| The token gateway ([pixil98/token-gateway](https://github.com/pixil98/token-gateway)), a sidecar in XWiki's pod, and its Service `xwiki-gateway` | `xwiki_deployment.yaml`, `xwiki_service.yaml` |
| The machine-to-machine checks | `m2m_check_job.yaml`, `m2m-lib.sh`, `m2m-check.sh`, `m2m-unprepared.sh` |
| The account check | `account_check_job.yaml`, `account-check.sh` |
| The permissions check: a stand-in campaign-manager's role, initial permissions and permission check, and the Job that tries them. The check and the Job are gone; see below | `perms_blueprint.yaml` |

Nothing is configured in XWiki's admin UI. The superadmin account exists only
so the bootstrap Job can grant the first rights. Production needs a different
answer for that.

## Groups

The authentik groups all start with `xwtrial`, and the `wiki_groups` claim
carries them to XWiki, which keeps memberships in step with the claim:

| authentik group | Purpose |
|---|---|
| `xwtrial` | Base group; may log in to the trial wiki |
| `xwtrial-c1-read` | Can view the `TrialC1` space |
| `xwtrial-c1-write` | Can view and edit the `TrialC1` space |
| `xwtrial-admin` | XWiki admin |
| `xwtrial-service` | Services acting as campaign-manager in the wiki; XWiki admin |

## Service users

A service account's token swap gives authentik a user named
`<service account>@<namespace>`, set by the source's property mapping. The
blueprint creates `m2m-client@xwiki-trial` ahead of its first swap and puts it
in `xwtrial-service`, so its token carries that group like a person's would.
Left to the swap, authentik would create the user with an expiry and its
cleanup task would delete it.

## Token gateway

XWiki only accepts bearer tokens marked `typ: at+jwt` (RFC 9068), and
authentik marks its access tokens `typ: JWT`
([authentik#22070](https://github.com/goauthentik/authentik/issues/22070)).
Services call XWiki's API through the gateway,
[pixil98/token-gateway](https://github.com/pixil98/token-gateway), at
`xwiki-gateway:8081` instead. For each request, it:

1. checks the authentik token: signed by the machine-to-machine provider's
   key (RS256), its issuer, audience `xwiki-trial-m2m`, an expiry that hasn't
   passed, and a subject
2. copies its claims into a new token marked `at+jwt`, with the same expiry
   and the gateway as issuer, signed with a key the gateway makes when it
   starts and keeps only in memory
3. passes the request on to XWiki on `127.0.0.1:8080` with the new token

XWiki reads the gateway's public key from `http://127.0.0.1:8082/jwks`, which
only the pod can reach. XWiki accepts plain HTTP for keys only from a
loopback address. `oidc.externalToken.userIssuer` records authentik as the
users' issuer, so they stay the same XWiki users once XWiki takes authentik's
tokens directly.

The gateway refuses with 401 and a plain-text body, and never passes a
refused request on. Its repo's tests cover the refusals: no token, another
scheme, not a JWT, another key, an unpublished key, HMAC with the public key,
unsigned, another issuer or audience, expired, no expiry, no subject. It was
first tried here built from source (commit e025a9a).

The m2m check's steps 3 to 7 cover it in the cluster: writing a page and
reading `TrialC1` through the gateway, XWiki still refusing authentik's token
sent directly, and the gateway refusing a missing, malformed or altered
token. Read them with `kubectl -n xwiki-trial logs job/xwiki-m2m-check`.

The gateway makes a new key on every start, and XWiki fetches keys again
when a token arrives signed with one it doesn't know. To check that without
restarting XWiki, only the gateway was restarted on 2026-12-25, by stopping
its process from a temporary debug container (`kubectl debug --target
token-gateway`, running as the gateway's user, outside git). XWiki kept
running, and the m2m check run after it (commit f37e96e) passed: the write
and read through the gateway worked with the new key. The debug container
stays in the pod's spec, stopped, until the pod is replaced.

## Manual checks

These need a browser login, so a person has to run them:

1. In authentik, add your account to `xwtrial-c1-read`. Open
   `https://wiki-trial.onioncartography.com`, log in, and confirm you're in
   `XWiki.xwtrial-c1-read` and can view but not edit `TrialC1`.
2. Remove yourself from `xwtrial-c1-read` in authentik and don't log out.
   Note how long until `TrialC1` stops being visible. `oidc.userinforefreshrate`
   is 2 minutes here.
3. Deactivate a test account while it has a session, and confirm the session
   ends at the next re-check.

## Service user check

Does a pre-created service user survive, and does a generated one get
deleted? Two Jobs swap tokens:

- `xwiki-m2m-check` swaps several times as `m2m-client`, whose user the
  blueprint created.
- `xwiki-m2m-unprepared` swaps once as `m2m-unprepared`, which has no user
  until that swap.

authentik's cleanup task runs every 5 minutes, at minutes 4, 9, 14 and so on.
Look at both users from the authentik worker:

```sh
ak shell -c '
from authentik.core.models import User
for name in ["m2m-client@xwiki-trial", "m2m-unprepared@xwiki-trial"]:
    u = User.objects.filter(username=name).first()
    print(name, u and (u.pk, [g.name for g in u.groups.all()], u.attributes.get("goauthentik.io/user/expires")))
'
```

- **Right after the Jobs finish:** `m2m-unprepared@xwiki-trial` has an
  expiry 10 minutes out, the life of its Kubernetes token.
  `m2m-client@xwiki-trial` has none, and keeps the ID it had before the Job.
- **After the first cleanup past that expiry:** `m2m-unprepared@xwiki-trial`
  is gone. `m2m-client@xwiki-trial` is still there and still in
  `xwtrial-service`.

## Account check

If the token gateway doesn't work out, campaign-manager falls back to
calling XWiki with a password for its own XWiki account, until authentik can
issue access tokens XWiki accepts. The `xwiki-account-check` Job checks that
this works, and that an ordinary account can't make the same calls. Bootstrap makes two local accounts, with
passwords from `passwords_job.yaml`:

| Account | Stands in for | Rights |
|---|---|---|
| `TrialService` | campaign-manager's account | XWiki admin, through `xwtrial-service` |
| `TrialPlain` | an ordinary person | only what every logged-in user gets, through `XWikiAllGroup` |

`TrialService` makes a campaign space `TrialC2` with its rights and group
page, then deletes them. `TrialPlain` tries to give itself rights on
`TrialC1`, add itself to `xwtrial-c1-write`, make a group page and delete a
campaign page. Each of those must be refused. Read the result with
`kubectl -n xwiki-trial logs job/xwiki-account-check`.

## Permissions check

The permission check and the Job that tried it were removed when
campaign-manager's real blueprint (`manifests/authentik/campaign_manager.yaml`)
took over its endpoints: authentik binds each endpoint to one check. The real
blueprint deletes the trial's check before adding its own. Both files are in
git history at cb7ddec. The stand-in role, users and groups are still in
`perms_blueprint.yaml` until teardown.

Can campaign-manager manage the members of only the groups it creates, and
nothing past them? `perms_blueprint.yaml` sets up a stand-in, the service
account `perms-cm`, with what campaign-manager would get:

- the role `xwtrial-cm`, with global permissions to create groups, view
  groups and users, and change users (to ban people)
- initial permissions on that role: when it creates a group, authentik gives
  the role view, change, delete, and add and remove members on that group
  alone
- the permission check `xwtrial-cm limits`, bound to creating and changing
  groups and changing users, which applies only to holders of the role

`perms_check_job.yaml` runs `perms-check.sh` as `perms-cm`, with
`CHECK_BOUND` saying whether the check is there yet. The groups and users it
acts on are made by the blueprint and stand in for real ones:
`xwtrial-perms-base` for `campaigns`, `xwtrial-perms-privileged` for
`campaigns-admin` or another app's admin group (it has no bindings, so
getting into it grants nothing), a person to ban, a member of the privileged
group, and another service's account.

Results, 2026-12-25 (commits 221bc4c without the check, cb7ddec with it):

| Step | No check | With the check |
|---|---|---|
| Create a campaign group under the base group, and a role group under it | works | works |
| Add a person to its own group, remove them, change its own group | works | works |
| Ban a person and unban them | works | works |
| Add a person to a group it didn't create, or change one | refused by authentik | refused by authentik |
| Create a group under the privileged group, with itself as a member | **works** | refused |
| Create a group with the privileged group as its child | **works** | refused |
| Move its own group under the privileged group | **works** | refused |
| Create a group under one of its role groups | works | refused |
| Replace a whole group with PUT | works | refused |
| Add itself to the privileged group by editing its own user | **works** | refused |
| Change a person's other fields | works | refused |
| Ban a member of the privileged group | **works** | refused |
| Deactivate another service's account | **works** | refused |

Without the check every escalation worked, and was undone right after. With
it, authentik's log shows each refusal as the check's, with the reason it
gives. Read the run with `kubectl -n xwiki-trial logs job/xwiki-perms-check`.

The check only runs while authentik's custom permissions flag is on (Admin >
System > Settings > Flags). It was turned on by hand for this trial: system
settings can't be set from a blueprint. Turning it off disables the check
silently, so the escalations would work again.

## Teardown

1. Change both blueprints' entries to `state: absent` and let them apply, so
   authentik deletes the groups, users, providers, applications, source,
   mappings, role, initial permissions and permission check. If
   `m2m-unprepared@xwiki-trial` still exists, delete it too. Leave the custom
   permissions flag on if the real permission check exists by then.
2. Delete `flux/apps/xwiki-trial.yaml` and this directory. Flux prunes the
   namespace and the blueprint Secret.
