# Pebble push relay

The relay serves device-authenticated push registrations and mailbox watches. The Flutter migration now adds bounded inventory discovery for historical watches whose local account has already been removed.

## Watch inventory

```http
GET /v1/watches?after=account-063
Authorization: Bearer <device_id>:<device_secret>
```

Omit `after` for the first page. Authentication determines the device scope; query parameters cannot select another device. A response contains only account IDs and a pagination cursor, never mailbox addresses, provider credentials, native push tokens or provider sync cursors.

```json
{
  "account_ids": ["account-064", "account-065"],
  "next_after": null
}
```

Each page has at most 64 IDs, ordered by the database account-ID key. A non-null `next_after` equals the last returned ID. Continue from that cursor; `null` ends the scan. IDs and cursors are bounded to 512 bytes and use ASCII URL-unreserved characters, excluding standalone `.` and `..`. Pebble-generated UUID account IDs satisfy this contract. Unsafe legacy IDs fail closed instead of returning a misleading partial page and require repair before discovery can finish.

Missing or incorrect device credentials return 401. Invalid cursors return 400. Inventory storage errors return a fixed 500 response without database details. This endpoint does not modify watches; the existing authenticated `DELETE /v1/watches/<account_id>` performs removal.

## Flutter migration behavior

A newly confirmed **Sync mailbox watches** action starts one persisted inventory scan. The authorized Flutter writer keeps the cursor encrypted and queues only IDs absent from its current profile. It alternates inventory pages and queued deletions, with one page or at most three deletions in a five-second network pass. A cursor advances only after the page's absent IDs have durable cleanup intents. Background recovery never replays mailbox-credential uploads.

Changing relay URL cancels the unfinished scan, while already recorded cleanup intents retain their original relay/device scope. Confirmed whole-device removal clears the scan. Existing upload success/failure counts do not represent inventory completion or pending cleanup.

The Tauri adapter in this source tree preserves the opaque Flutter scan field through shared-record updates and clears it on relay/device-scope reset. Rebuild that adapter before switching between clients; an already built older client may discard the field.

Deploy an updated relay to use inventory discovery. Older relays returning 404/405 keep existing mailbox-watch uploads working; the client stops inventory probes until another confirmed sync. This source change does not deploy or restart a relay. Runtime tests, builds and device acceptance remain deferred under the migration handoff instructions.
