# xwiki-trial

A throwaway trial of XWiki as the replacement for DokuWiki. It also tests
machine-to-machine auth through authentik with Kubernetes service account
tokens. Everything lives in the `xwiki-trial` namespace, except one blueprint
Secret in `auth`. Delete the whole thing once the trial is written up (see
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

## Teardown

1. Change the blueprint's entries to `state: absent` and let it apply, so
   authentik deletes the groups, m2m-client's user, providers, applications,
   source and mappings. If `m2m-unprepared@xwiki-trial` still exists, delete
   it too.
2. Delete `flux/apps/xwiki-trial.yaml` and this directory. Flux prunes the
   namespace and the blueprint Secret.
