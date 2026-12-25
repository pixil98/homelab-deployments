# authentik

Blueprints for the apps this cluster fronts. authentik itself comes from the
core profile (`20_platform/auth`); everything here is configuration applied to
it as blueprint secrets, picked up by the `goauthentik.io/blueprint` label.

authentik is the identity provider **and** the membership record: which
campaigns a person belongs to, and in what role, is stored here and nowhere
else. campaign-manager is the only thing that writes it, and the apps read
it from token claims (see below).

## Blueprints

| File | What it sets up |
|---|---|
| `campaigns.yaml` | The fixed groups (`campaigns`, `campaigns-admin`, `campaigns-wiki-emergency`) and the two scope mappings every app reads: `campaigns` and `wiki_groups` |
| `campaign_manager.yaml` | campaign-manager's account: its role, initial permissions, permission check and service user, and the provider it calls authentik's API through. Also the provider people log in to it with, through mpr |
| `kubernetes_source.yaml` | ugre's Kubernetes service account issuer, so pods can swap their service account tokens for authentik tokens |
| `device_code_flow.yaml` | The device code login mpr uses |
| `mapper_provider.yaml`, `wiki_provider.yaml` | Mapper's and DokuWiki's logins |
| `login_sources.yaml`, `google_source.yaml`, `discord_source.yaml` | How people log in and sign up |

The blueprints that use `campaigns.yaml`'s groups and mappings, or the
Kubernetes source, apply those blueprints first.

## Groups and claims

`DESIGN.md` at the root of this branch is the contract. In short:

```
campaigns                        everyone in a campaign is under it; gates the apps
├── campaigns-admin              global admins, by hand
└── campaigns-<id>               a campaign's record, made by campaign-manager
    ├── campaigns-<id>-officer   role groups, made by campaign-manager;
    └── campaigns-<id>-member    membership is the record of who is in it
campaigns-wiki-emergency         wiki-wide admin, normally empty
```

campaign-manager writes each role group's permissions into its attributes,
and the mappings copy them, so neither mapping knows what a role is:

- `campaigns` emits `{"campaigns": {"<id>": ["read", "write"]}, "campaign_admin": false}`
  for Mapper and campaign-manager.
- `wiki_groups` emits flat names, such as `campaigns-<id>-read`, which is what
  a wiki's group rights match on.

Both walk `all_groups()`, so membership through a child group counts, as it
does for app bindings. A mapping that fails leaves its claims out and authentik
still issues the token, so every app treats a missing claim as no access.

The claim is named `wiki_groups` rather than `groups` because the wiki also
requests `profile`, whose stock mapping already emits a direct-only `groups`,
and claims from every granted scope are merged: two mappings writing the same
key would leave the winner down to processing order.

## campaign-manager's limits

campaign-manager can create groups and manage the members of only the ones it
created (initial permissions). Authentik's permissions alone would still let
it into any group that isn't a superuser group, so a permission check limits
it further. The XWiki trial showed both (`manifests/xwiki-trial`, permissions
check). The check only runs while authentik's custom permissions flag is on
(Admin > System > Settings > Flags), which was turned on by hand: blueprints
can't set it. An authentik upgrade that renames an endpoint disables a check
silently, so a Job that tries each escalation and expects a refusal should
run after every upgrade. The trial's (`perms-check.sh`, in git history) used a
stand-in role; the real one comes with campaign-manager's deployment.

## Moving off the first prototype's groups

The first prototype used `mapper`, `mapper-admin` and `mapper-<slug>-<role>`
groups, with the campaign and role read from group names. Its
campaign-manager is gone. `mapper` and `mapper-admin` are still in authentik,
no longer managed by any blueprint, so the admins in `mapper-admin` keep their
membership until they're added to `campaigns-admin` by hand. Delete both
groups after that: deleting `mapper` also deletes the old app bindings on it,
which until then still let its members into Mapper and the wiki.

## Note on campaign IDs

The ID appears in group names, wiki paths and application launch URLs. For a
workplace that has not gone public, the fact that a campaign exists is itself
sensitive, so an ID naming the employer leaks it to anyone who can see any of
those surfaces. campaign-manager generates random IDs and keeps the display
name only as an attribute of the campaign group.
