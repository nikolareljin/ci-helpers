# Distributing to app platforms

App platforms publish an app listing or a build slot, not a package version.
A `distribute-*` workflow submits to the platform and stops at the platform's
own gate: a review, a draft, or a manual "push to production". This page
records, per platform, whether such a workflow can run headless in CI, and
lists the manual steps where it cannot.

Workflows: [`distribute-amazon-appstore.yml`](workflows.md#distribute-amazon-appstoreyml).
The verdicts below are the input for building the others
(https://github.com/nikolareljin/ci-helpers/issues/130).
The verdicts below are the input for building the `distribute-*` workflows
(https://github.com/nikolareljin/ci-helpers/issues/130). Built so far:
[`distribute-facebook-instant-games.yml`](workflows.md#distribute-facebook-instant-gamesyml).

All sources were checked on 2026-12-10. Vendor pages change; check the source
again before relying on a verdict.

| Platform | Verdict | Ends at |
|---|---|---|
| Amazon Appstore (Fire tablets, Fire TV) | Buildable | Commit of an edit (submission to the Appstore) |
| Facebook Instant Games | Buildable, Instant Games only | Uploaded bundle; production push is a separate call |
| Meta Quest / Horizon | Not buildable | Build on a release channel or a draft |
| Unity | Belongs in build, not distribute | A build artifact |
| LinkedIn app | Not buildable: no API | Portal-only review |

## Amazon Appstore

Verdict: buildable as a workflow; built as
[`distribute-amazon-appstore.yml`](workflows.md#distribute-amazon-appstoreyml).

- API: the App Submission API, a REST API for apps that already exist in the
  Appstore. The first version of an app is submitted in the Developer Console.
  Calls go to `https://developer.amazon.com/api/appstore/v1/...`. That base
  comes from Amazon's Python example and the OpenAPI reference
  (`host` and `basePath`); the prose pages do not state a host.
- Auth: OAuth 2.0 client credentials. `POST https://api.amazon.com/auth/o2/token`
  with `grant_type=client_credentials`, the client ID and secret of a security
  profile, and scope `appstore::apps:readwrite`. Tokens last 3600 s.
- Headless: yes. A person creates the security profile once in the Developer
  Console (My Settings > API Access); the token call needs no login.
- Vendor binary: none.
- Flow: create an edit, replace the APK, commit the edit. Only one open edit
  per app; an app in review returns HTTP 412. Replace and commit take
  `If-Match` with the ETag of the APK and of the edit; each APK in an edit
  carries its `versionCode`.
- Limits: APK only (no Android App Bundle), no web apps, no LAT versions.
  Content rating, availability, pricing and DRM stay in the Developer Console.
- Ends at: the commit submits the version to the Appstore. Publication takes
  hours and is outside the API; an app under review cannot be edited.

Sources:

- https://developer.amazon.com/docs/app-submission-api/overview.html
- https://developer.amazon.com/docs/app-submission-api/auth.html
- https://developer.amazon.com/docs/app-submission-api/flows.html
- https://developer.amazon.com/docs/app-submission-api/python-example.html
- https://amzndevresources.com/appsubapi/swagger-en/oas-en.yml (the OpenAPI reference)

## Facebook Instant Games

Verdict: buildable as a workflow, for Instant Games only. Other Facebook app
types host no bundle, so there is nothing to upload.

- API: Graph API bundle upload in two steps:
  `POST https://graph.facebook.com/v24.0/{app-id}/uploads` returns a session
  ID, then `POST https://rupload.facebook.com/{namespace}/upload:{session-id}`
  sends the ZIP. Bundle management (list, push to test, push to production)
  is under `https://api.facebook.com/instant-games/assets/{app-id}/`.
- Auth: the upload takes a user access token or a System User access token
  with admin or developer role on the app. Both are valid. A user token comes
  from the Web Hosting tab ("Get Asset Upload Access Token"), the Graph API
  Explorer or the Access Token Tool. Tokens with the `EAA` prefix (Facebook
  user, System User) use namespace `fb_game_bundle`; tokens with the `GG`
  prefix (Gaming user) use `gg_graph_api`. Listing, test assignment, rollout
  and push to production take the app credentials as
  `Authorization: Bearer {app-id}|{app-secret}`; the docs state that upload
  tokens are refused by listing, test assignment and rollout.
- Headless: yes, with a System User token generated with expiration "Never".
  The upload page states no lifetime for a user token, so a personal token
  does not suit CI.
- Vendor binary: none.
- Ends at: an uploaded bundle that is not live. Going live is
  `POST .../push-to-production` with the `bundle_instance_id`, after
  processing finishes. A workflow can stop at upload, or push as an opt-in.

Sources:

- https://developers.facebook.com/documentation/games/launch/upload-bundle
- https://developers.facebook.com/blog/post/2025/07/31/web-and-instant-games-changes/

## Meta Quest / Horizon

Verdict: not buildable as a workflow under this repository's rules. The upload
itself can run headless, but the tool cannot be installed the way every other
tool here is.

- API: none documented as REST. Uploads go through the vendor binary
  `ovr-platform-util upload-quest-build`.
- Auth: `--app-id` plus `--app-secret`, or a user token from the Developer
  Dashboard. The app secret works without a login.
- Headless: yes, with `--app-secret`.
- Vendor binary: required, and it fails the pin rule:
  - no published checksum and no versioned download URL; the tool has
    `self-update`, which moves to the latest release;
  - the Linux build is marked experimental and downloads from a URL that
    carries an access token parameter;
  - no license names the utility. The Meta Platform Technologies SDK License
    Agreement grants use "solely to develop, test, and/or distribute your
    Application" and says nothing about CI; no text found permits or forbids
    pinned CI use.
- Ends at: the build on the release channel named by `--channel`, or a draft
  (`--draft`, or no age group) published later from the Developer Dashboard.

What would make it buildable: a versioned Linux download with a published
sha256 and a license that allows CI use. Until then, use the checklist.

Manual checklist:

1. Build the APK (or use the build artifact of the release run).
2. On a workstation, run `ovr-platform-util upload-quest-build --app-id <id>
   --app-secret <secret> --apk <file> --channel <channel> --age-group <group>`.
3. In the Developer Dashboard, check the build on the channel, then publish
   the draft or move it to the release channel.

Sources:

- https://developers.meta.com/horizon/resources/publish-reference-platform-command-line-utility/
- https://developers.meta.com/horizon/licenses/
- https://communityforums.atmeta.com/discussions/dev-general/ovr-platform-util-on-linux/965220

## Unity

Verdict: belongs in build, not distribute. Unity Build Automation produces a
player build (APK, IPA, desktop); it does not publish to a store. The store
upload is one of the rows above, or the Google Play and App Store guides.

- API: Unity Build Automation REST API, V2 at
  `https://build-automation.services.api.unity.com/v2`. V3 on the same host
  covers only projects and source-control connections; build targets, builds
  and artifacts stay on V2.
  The V1 host `build-api.cloud.unity3d.com` is removed on 2026-12-21.
- Auth: HTTP Basic with a service account key ID and secret, created in the
  Unity Cloud Dashboard (Administration > Service Accounts), with the
  Automation User role. A token-exchange Bearer token is refused with
  `401 Untrusted issuer`; the V3 reference refuses the legacy API key.
- Headless: yes.
- Vendor binary: none.
- Ends at: a finished build whose artifact can be downloaded.

A future build workflow that triggers a Build Automation target and downloads
the artifact fits next to the Unity preset in [Presets](presets.md#unity); a
`distribute-*` workflow then takes that artifact.

Sources:

- https://support.unity.com/hc/en-us/articles/51178448254356-How-do-I-migrate-my-Unity-Build-Automation-UBA-REST-API-calls-from-V1-to-V2
- https://docs.unity.com/en-us/oas-build-automation-client/latest
- https://docs.unity.com/en-us/services-web-apis/service-account-auth

## LinkedIn app

Verdict: not buildable. LinkedIn documents no API to create an app, request a
product or submit for review. Access is requested and reviewed in the
Developer Portal, and granted at LinkedIn's discretion. A workflow could
only no-op or fail, so none is provided.

Manual checklist:

1. Sign in to https://developer.linkedin.com/ and open My Apps > Create App;
   have a super admin of the company LinkedIn Page verify the app.
2. On the Products tab, request each API product the app needs.
3. If a vetting survey appears, complete it within 21 days, or the request is
   marked Insufficient Details.
4. For tiered products (Marketing, Community Management), start at the
   Development tier; request Standard tier with the access form and a screen
   recording of the app.
5. Community Management API must be the only product on its app; use a
   separate app for it.
6. Check status under My Apps > Products. A rejected Development tier request
   needs a new app; an Insufficient Details request shows Reapply.

Sources:

- https://learn.microsoft.com/en-us/linkedin/shared/linkedin-api-partner-support-guide
- https://learn.microsoft.com/en-us/linkedin/marketing/community-management-app-review
- https://learn.microsoft.com/en-us/linkedin/marketing/increasing-access
