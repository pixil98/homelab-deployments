# Wiki

DokuWiki at `wiki.${cluster_domain}`. There is no database: pages, media,
accounts, ACL rules and plugins are plain files on one volume
(`dokuwiki-data`), backed up nightly by VolSync the same way as Mapper's.

Access is driven by the same campaign data as Mapper. authentik puts group
names built from the user's campaign permissions in the `wiki_groups` claim
(`manifests/authentik/campaigns.yaml`), DokuWiki replaces the account's groups
with that list, and ACL rules on each namespace decide who can read it.
DokuWiki is a stopgap until XWiki replaces it (`DESIGN.md`).
A campaign lives in its own namespace, so campaigns cannot see each other. One
shared namespace, `handbook:`, is readable by every campaign.

## Where things live

| What | Where | Changed by |
|------|-------|------------|
| Settings (login, privacy, access defaults) | `dokuwiki_config.yaml`, mounted as `conf/local.protected.php` and `conf/plugins.protected.php` | git only; the admin UI shows them as locked |
| Plugins (`oauth`, `oauthgeneric`) | pinned `tag@commit` in `prepare-storage.sh` | Renovate |
| Base ACL rules | `acl.auth.php` here | git; rewritten into the volume on every start |
| Campaign ACL rules | `conf/acl.auth.php` on the volume | the ACL manager (the first campaign-manager added them over the API) |
| Accounts | `conf/users.auth.php` on the volume | the oauth plugin, from authentik, at every login |
| Pages and media | `data/` on the volume | people |

`prepare-storage.sh` runs as an init container before every start. It installs
the pinned plugins, rewrites the base ACL rules while carrying every other rule
over, and creates the empty user file on first start. Editing it or
`acl.auth.php` changes the generated ConfigMap's name, which rolls the pod.

## Permission model

Nothing is readable unless a rule grants it (`* @ALL 0`). Each campaign gets
rules on its own namespace only, and the base group carries the handbook:

| `wiki_groups` name         | ACL rule, as stored                                   | Grants                              |
|----------------------------|-------------------------------------------------------|-------------------------------------|
| `campaigns`                | `handbook:* @campaigns 1`, `start @campaigns 1`       | read the handbook and landing page  |
| `campaigns-admin`          | `handbook:* @campaigns%2dadmin 16`                    | look after the handbook             |
| `campaigns-<id>-read`      | `<id>:* @campaigns%2d<id>%2dread 1`                   | read the campaign                   |
| `campaigns-<id>-write`     | `<id>:* @campaigns%2d<id>%2dwrite 16`                 | read, edit, create, upload, delete  |
| `campaigns-wiki-emergency` | `superuser` setting, no rule                          | everything, including the admin UI  |

Nothing writes the per-campaign rules: the next campaign-manager sets rights
in XWiki, not here. Until XWiki replaces DokuWiki, a campaign's rules go in
through the ACL manager. The first prototype's rules, on `mapper` groups, are
still in the live file, carried over like any rule git doesn't own; they grant
nothing once those groups are deleted.

DokuWiki stores group names in ACL rules URL-encoded, hyphens included, hence
the `%2d`. The ACL manager and the API encode for you; only a rule written by
hand needs it.

Because a campaign's existence is itself sensitive (see
`manifests/authentik/README.md`), the rules are backed by settings that keep
other campaigns out of sight, not just out of reach. These were checked as a
member of one campaign, in a local run of this image and config, before
switching over:

- Search, title lookup, recent changes and the page index list only readable
  pages. The index needs `sneaky_index`, which is set; without it, every
  namespace name shows up there.
- A page in another campaign and a page in a namespace that does not exist both
  answer "permission denied", so guessing slugs reveals nothing.
- `conf/` and `data/` are not reachable over HTTP; media goes through
  DokuWiki's ACL check like pages do.

The landing page `start` is readable by everyone, so do not link campaigns from
it — a link shows the slug even to people who cannot follow it.

## How group sync actually behaves

From the oauth plugin's `OAuthManager.php`:

- The first login creates the account, matched on email afterwards, so the
  `email` claim is required. There is no sign-up, password or profile page.
- Each time the plugin fetches the claims it replaces the account's groups with
  `wiki_groups`, keeping only DokuWiki's own `user` and `generic` groups, which
  no rule mentions. It fetches them at login, and again whenever a session older
  than `auth_security_timeout` (15 minutes) is used, using the refresh token
  that `offline_access` grants. Someone removed from a campaign in authentik
  therefore loses it here within about 15 minutes, without logging in again. If
  authentik refuses the refresh, the session is logged out.
- Nothing has to be created on the wiki side for a group. DokuWiki groups are
  just names on the account and in the rules, so a claim value with no rule
  grants nothing, and a rule added before anyone logs in simply waits.

## Content layout

```
handbook:     shared reference, read-only, maintained by us
<slug>:       one per campaign, private to that campaign's groups
templates:    source for seeding; no rule grants it, so only admins see it
```

Seeded pages fork the moment they are copied — improve a guide six months later
and existing campaigns never see it. So the split is by whether a page is meant
to be edited: working documents a campaign fills in (charts, lists, meeting
notes) get copied into `<slug>:` at provisioning time; reference material that
should stay canonical lives in `handbook:` and is never copied.

## Campaigns from campaign-manager

The first prototype of campaign-manager added each campaign's rules and
seeded its pages through DokuWiki's JSON-RPC API, as a local superuser
account with an API token the wiki minted for it. It was removed on
2026-12-25, along with the API, that account and its token. The `epic` test
campaign's rules and pages are still on the volume, but its groups are gone
from authentik, so the rules grant nothing.

The next campaign-manager talks to XWiki instead (`DESIGN.md` at the root of
this branch). Until XWiki replaces DokuWiki, a campaign's rules go in through
the ACL manager.

## Break-glass

There is no local administrator. `campaigns-wiki-emergency` in authentik is the superuser,
and if authentik is unreachable nobody can log in. The way in is then the files
themselves: pages are plain text under `/storage/data/pages/<namespace>/`, and
`kubectl -n wiki exec deploy/dokuwiki` reaches them. Settings are read-only
mounts, so changes to them go through git.

## Upgrades

The image tracks `stable` by digest rather than a release tag. DokuWiki's tags
carry a hotfix letter (`2026-07-14c`) that Renovate's versioning cannot order,
so a tag pin would miss hotfixes; with the digest, every release and rebuild
arrives as an image digest PR. The image refreshes DokuWiki's bundled files
on start, so an upgrade needs nothing else.

Plugin pins are tracked by a custom manager in `renovate.json` on the
production branch, which is where Renovate reads its configuration for every
branch.
