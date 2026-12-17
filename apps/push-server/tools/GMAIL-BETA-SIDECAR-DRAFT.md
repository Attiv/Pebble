# Pebble Gmail invite beta: isolated vitta sidecar (approval draft)
Not deployed. No real mailbox addresses, credentials, or logs belong in this file.

## Observed baseline
Ubuntu 22.04 x86_64, glibc 2.35. Caddy is active; existing Pebble HTTPS health 200; the existing IMAP/163 routes are to remain unchanged. Candidate loopback port 8879 was unoccupied at inspection. The intended beta hostname resolves like the zone's wildcard; it did not have a verified working HTTPS health endpoint. Do not claim DNS resolution is a deployed route.

## Reversible two phases
1. Independently install a pinned, hash-verified Linux candidate based on the three-invite source revision (previous Ubuntu candidate tested the single-pilot revision and is not sufficient). Prepare separate binary location, dynamic/no-login service identity, StateDirectory=pebble-gmail-beta, private SQLite and dedicated fresh keys; bind only 127.0.0.1:8879. Initially disable all outbound notification/provider functionality and do not install production credentials. Inspect loopback health, absent real records, failed-closed routes, shutdown/restart. Exact separate process name: pebble-gmail-beta.service. Do not mount, inspect or copy the existing production database, credentials, terminal processes or auth apps. No production service restart or shared DB migration.
2. After the owner approves the exact HTTPS endpoint and Google Testing setup, add an explicit new Caddy hostname `pebble-gmail-beta.vitta.eu.org`; do not edit the old site's paths or switches. Validate regenerated Caddy config before reload, verify production health and retained route behavior before/after, check the beta's certificate and callback unauthenticated rejection without sending mail. New OAuth Web client uses only `https://pebble-gmail-beta.vitta.eu.org/v1/gmail/oauth/callback`. The one authenticated Pub/Sub subscription uses exact endpoint and audience `https://pebble-gmail-beta.vitta.eu.org/v1/webhooks/gmail`, unique verified service identity with immutable sub and no private SA key. Do not create if Google requires billing or verification submission. Pin identities, deny wrong tokens, no anonymous legacy hook. Log only policy/status counters; do not log query strings, form bodies, auth headers, APNs device identifiers, email, or raw Google errors.

Before allowing pilot enrollment: keep Google OAuth External/Testing with exactly the three addresses approved by the owner; service `GMAIL_INVITE_BINDINGS_FILE` accepts only its matching one opaque device+account+verified Google identity binding for each selected mailbox (max three), with an owner-only regular file. Enrollment must be explicit in the app with a separate relay registration and secure credential storage; do not switch existing phone-wide push URL or let uninvited devices bootstrap on the staged server. Do not offer legacy watch sync or Outlook routes on this vhost. Add separately reviewed, invitation-gated beta device registration only when the isolated client path is implemented/vetted. Rollout requires attention to the seven-day OAuth Testing refresh expiry, and the user personally completes Google consent. No real notifications while staging.

### Minimal incoming route thought draft (not applied)
Use equivalent Caddy routing for the actual installed version, verify on an isolated config before deployment. During phase 1 the site is absent. During phase 2 only known Google callbacks are proxied; device enrollment remains unavailable until reviewed. Set 'log { output discard }' or equivalent for beta, and ensure upstream/proxy logs redact OAuth parameters across the path.
```caddyfile
pebble-gmail-beta.vitta.eu.org {
    @google path /v1/gmail/oauth/callback /v1/webhooks/gmail
    handle @google {
        reverse_proxy 127.0.0.1:8879
    }
    handle {
        respond 404
    }
}
```
No global TLS, DNS zone policy, production Caddy site or existing listener edit. If a normal service restart/reload for this addition would interrupt service, stop and confirm. Availability and rollout are not inferred from DNS or a local /healthz response alone.

### Runtime isolation
Sandbox minimum for separate unit: NoNewPrivileges, private temporary storage, restrict capabilities, protected system/home, StatefulDirectory only to beta, loopback listener. Use dedicated mode-0600 provider configuration and service credential injection after approval; never copy real phone/desktop Google secrets. The disabled smoke is run without APNs configuration. To actually deliver notifications, get explicit authority to let this process use the existing approved APNs topic/auth route (or a separate APNs credential) without broadly copying existing signing secrets; prove recipient and no 163 disruption.

### Rollback
Disable the beta only: block/undo only the new hostname, stop the beta unit and leave the old service untouched. Turn off Google push subscription and OAuth trial consent independently only with separate authorization. Existing IMAP/APNs scope, production database, routing and user installs stay in place. Preserve encrypted beta data only for a disclosed/approved window when applicable; staged empty DB has no customer data.
