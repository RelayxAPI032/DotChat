# DotChat API
HTTPS JSON. Authorization Bearer device token except GET /health, POST /pair {code} -> {token}. POST /logout returns Ack {ok:true}. Errors include message.
All timestamps are integer milliseconds. All ids strings. Swift records in ios/DotChat/Models.swift mirror these objects.
- GET /state -> {projects:[Project],chats:[Chat],seq:Int} includes fixed id "dots".
- GET /plugins -> [{id:string,name:string,description:string,isAccessible:Bool,isEnabled:Bool,installUrl?:string}]. Requires device authorization. This read-only directory reflects the Linux user's Codex app/list, up to ten pages of 100 entries, deduplicated by ID. A connector needs both flags to be available. The optional installation link is restricted to HTTPS on chatgpt.com without credentials, custom ports, query parameters or fragments. No server-side installation, OAuth or configuration changes occur. Unavailable engines return 501, lookup failures and timeouts return 503. A successful empty directory returns [].
- A leading `[$Name](app://id)` on the current /send text selects an app, optionally after the iPhone search instruction. The marker must end at whitespace or end of text. The server checks the ID, name and both availability flags again with the active thread before passing a structured mention to turn/start. Missing authorization fails the turn. Old messages, files and scheduled prompts do not select apps. Existing project permissions and approval settings remain in force.
- GET /models -> [{id:string,efforts:string[],isDefault?:boolean,defaultEffort?:string,displayName?:string}]. Only the first two fields are required. Preserve all effort IDs as returned, in catalog order. An empty list means the server has no advertised levels for this model. Use the empty string to let Codex inherit an unspecified model or effort. Send IDs, never display labels. Codex reads the provider and any model_catalog_json itself. The server reads only the model defaults from config/read and the public picker fields of model/list.
- DOTCHAT_MODELS optionally limits the picker to comma-separated model IDs in the configured order. If a relay model lacks catalog metadata, set DOTCHAT_MODEL_EFFORTS='{"relay-a":["low","high"],"relay-b":["medium"]}' in the service environment, using only levels the relay actually supports. These arrays are fallback values only. They never extend a nonempty catalog list or expand the allowlist. Restart after changing environment variables.
- GET /messages?id=chatId&before=optionalMessageId -> {messages:[Message],more:Bool,seq:Int,historyRevision?:Int} ascending, latest 50.
- POST /send {id:chatId,requestId:UUID,text,model,effort,mode,projectId,sentAt?,attachments:[{name,path?,data?}]} -> Ack. Client generates chat UUID on first send. Empty projectId uses isolated chat directory. mode read-only or workspace-write. Attachments use project-relative path or base64 data, max 12 MiB combined. Request ID doubles as user message ID.
- POST /chat {id,title?,pinned?,archived?,delete?,projectId?} -> Ack. POST /stop {id,requestId?:UUID} -> Ack. POST /approve {id,approvalId,allow:Bool} -> Ack.
- POST /branch {id,messageId} -> new read-only Chat. Copies up to 50 entries through the selected assistant reply as text. Starts a fresh Codex thread on the next send, without files, tools or approvals. Messages may include an optional model string.
- GET /search?q= -> [Chat]. GET /history -> [{id,title,projectId}]. POST /import {id} -> Chat.
- WSS /events gives full JSON frames {seq:Int,type,chatId?,message?,messageId?,text?,chat?,historyRevision?}. type ready means refresh /state and latest messages. chat replaces header, delete removes chat, messageDeleted removes one Dot message, message upserts full record, delta appends text for messageId. Ignore frames <= snapshot seq. HTTP snapshot on reconnect.
- GET /files and /file with projectId,path for listing or download. POST /file with projectId,path,action and optional data,destination,overwrite,expectedModified.
- POST /steer {id,messageId,text} targets the in-flight assistant message and forwards a text-only turn/steer to Codex. A changed turn returns 409.
- GET /dots and /dots/proposal?id=, POST /dots/profile, /dots/task, /dots/forget and /dots/confirm. Scheduled tasks use the Dots chat.

## Delivery and recovery in v1.2

HTTPS submissions do not require a WebSocket, a prior state fetch or a model catalog request. Opening a blank composer creates no server record. Persist the outgoing body locally before attempting delivery. Use the same requestId and unchanged body after a timeout, lost response or restart. New messages use new UUIDs. An Ack confirms acceptance only. Check the assistant message and chat status for the outcome.

Concurrent identical submissions wait for the same acceptance. SQLite commits a request receipt, the chat header, the user message and the initial assistant message together before calling Codex. A retry of an accepted request receives the original Ack without running tools, creating another attachment or reviving a deleted chat. Request IDs are compared case-insensitively. The new request_receipts table holds only an ID and a body digest or cancellation marker. The original requests table stays compatible with v1.1. Older accepted requests have no digest and deduplicate by request ID and chat. Service restarts mark active tasks interrupted and never automatically repeat model or file operations.

- A 409 on /send indicates a busy chat or project. Retry with backoff on 409, 429, network failures or transient server errors. A 401 requires device authorization. Invalid content, permissions and attachment limits require user action.
- Reusing a requestId in another chat or changing a previously accepted v1.2 payload returns 422. For a new but invalid submission, validation failures leave no accepted receipt.
- Pass requestId to /stop when available. A scoped stop affects only that request. If it arrives before acceptance, it persists a cancellation marker and later delivery returns 410 without creating a chat. A stop after acceptance cannot undo a completed action. Legacy /stop with only id interrupts the current chat turn.

The sequence counter is shared by all chats in the running server process and resets on restart. Reconnect with a fresh /state and a latest /messages page for the selected chat. Keep separate snapshot sequence numbers for headers and messages. Buffer incoming events while snapshots load, discard events at or below their corresponding snapshot sequence, and merge messages by ID within the correct chat. A gap in the full stream requires resynchronization. While WSS is unavailable, poll HTTPS snapshots for pending work. Closing the socket leaves server tasks running.

Simultaneous /models requests share a single catalog lookup. Each accepted model turn uses its own Codex app-server process with the validated working directory and approval policy. Later turns resume the stored thread ID. A warm process shared across workspaces could inherit the wrong startup configuration or approval state, so opening the app does not launch a speculative conversation.

## Dot identity

GET /dots returns {name, role, user, memory, timezone, tasks, revision}. The default name is "Dot".
POST /dots/profile accepts optional name alongside the existing profile fields. POST /chat accepts
{id:"dots", title} but rejects delete:true and archived:true. Names are trimmed to 1–24 Unicode
code points and cannot contain control characters or line breaks. A rename increments the profile
revision and broadcasts the updated chat header. The fixed chat ID remains "dots".
Direct rename messages without attachments complete locally. For creative naming requests the
server consumes a final [[DOT_NAME:…]] line internally. Scheduled runs cannot rename Dot.

## Dot completion notifications

Authenticated POST /dots/push accepts {enabled:true,token,topic} or {enabled:false}
and returns Ack. The token is the APNs token in lowercase hex. The topic must match
the server's configured app bundle ID. Missing configuration or a topic mismatch
returns 409. The server selects the APNs environment. Registration is per paired
device. Logout, revocation and APNs 410 remove subscriptions. Completion of a Dot
text turn, scheduled text result, direct rename or proposal triggers a generic
notification with chatId "dots". No chat text is included. Local phone actions
and image uploads do not trigger this event.

## Dot message times and deletion

Dot chat headers in /state and chat events carry the profile timezone. A timezone
change broadcasts a new header. Clients can use GET /dots on older servers.
Use the same zone for calendar days, relative day labels and local clock time.
The first visible message, a change of day or a gap of at least five minutes
starts a new group. Grouping never changes message order.

Dot uses optional positive integer sentAt on /send and /image-message and repliedAt
on /image-message, in Unix milliseconds. These display hints are capped at server
acceptance time and excluded from request fingerprints. Missing values default to
server creation time. An image reply cannot precede its prompt. A text reply starts
as a placeholder. Its first public text replaces the placeholder via a full message
event with updated created. Later deltas preserve that time. The optional assistant
replyTo identifies the original user message even after it has been deleted.

Authenticated POST /dots/message/delete {messageId:UUID} returns Ack, including
when the row is already absent from Dot. A busy Dot turn returns 409. Each removal
increments historyRevision on Dot message pages and emits a messageDeleted frame
with chatId "dots", messageId and historyRevision. If a revision change was missed,
reload the latest page without merging an older prefix. Pending proposal cards
expire on deletion. Private uploads for the selected message are cleaned up on a
best-effort basis. Project files, request receipts, other messages, confirmed tasks,
memories, Codex threads and independently scheduled iPhone reminders are retained.

## Message images

The iPhone contacts the configured image provider directly. It accepts an HTTPS image
URL, a Base64 string or an image data URL, with a 256 MiB limit per decoded file, a
512 MiB limit for the JSON response, and a 100 megapixel / 32768 px edge limit.
Download retries only repeat the unauthenticated GET. Provider keys and signed URLs
are never sent to the paired server. Large originals are transient on the device.
For results over 12 MiB, the client creates a separate JPEG (at most 4096 px on its
longest edge) before synchronization. Existing server attachment limits still apply.

Authenticated `POST /image-message` saves a client-generated image without invoking Codex
or changing the chat's Codex thread. The request accepts only these fields.

```text
{id, requestId, assistantId?, prompt, model?, projectId?, sentAt?, repliedAt?, attachments?: [{name, path?, data?}], image: {name, data}}
```

- `id` is a chat UUID or `"dots"`. The UUID `requestId` identifies the user message and deduplicates retries.
  Supply a distinct `assistantId` UUID or let the server generate it. ID conflict checks ignore case.
- Trimmed `prompt` must contain 1–150000 characters. Trimmed `model` (max 180) and `projectId`
  (max 128) default to empty strings. The model is stored on the assistant message only.
- `attachments` defaults to `[]`. Up to 12 entries follow /send rules, each with exactly one
  authorized project-relative `path` or canonical base64 `data`, totaling at most 12 MiB.
  The separate `image` requires nonempty canonical base64 `data` (up to 12 MiB decoded) and
  a filename ending in .png, .jpg, .jpeg, .webp or .gif. Image names cannot start with a dot
  or contain slashes, backslashes, colons, asterisks or control characters. Names are limited
  to 180 characters and 255 UTF-8 bytes. The JSON body limit is 34 MiB.

Success returns `{ok:true, assistantId}` and broadcasts a completed chat, the user prompt and
an empty-text assistant message with one image at index 0, in that order. Fetch it via
`GET /upload?chatId=…&messageId=<assistantId>&index=0`. An identical retry returns the saved
assistant ID without new files, messages or events, even during a later turn. Changing only
`assistantId` on retry does not replace the stored reply. After deletion, a retry leaves the
chat deleted and echoes the supplied assistant ID or generates one if omitted. A busy chat
returns 409 for a new turn, a cancelled request 410, oversized content 413 and conflicting
IDs or changed content under an accepted request ID 422.

The next `POST /send` in the same chat and project automatically gives Codex the unseen
image-generation turns with up to six of the most recent valid generated and reference images.

Message.files remains the ordered string array. Optional media contains image entries
{index, name, kind:"image", projectId?, path?}. The zero-based index refers to files, including
non-images. For a project reference use GET /file with its projectId and path. Older messages
may omit media. Clients may infer images by extension and fall back to the filename.

Authenticated GET /upload?chatId=…&messageId=…&index=… reads an uploaded attachment by chat
(UUID or dots), message UUID and integer index 0–11. No client path is accepted. Missing or unsafe
files return 404, invalid queries 400 and missing authorization 401. Responses are limited to
12 MiB, use image/jpeg, image/png, image/webp, image/gif, image/heic, image/heif or
application/octet-stream, and include Cache-Control private, max-age=86400 and
X-Content-Type-Options nosniff.

## Conversation and generated image titles

Paired devices share the title settings. `GET /titles` and successful
`POST /titles` return `{enabled,model,instructions,pending,completed,failed,canTest,issue?}`.
Clients paired to pre-1.7.1 servers must tolerate the absence of `canTest`
and `issue`. The initial defaults are `true`, `"codex-review"` and `""`. The three numeric
fields count outstanding, successful and failed model jobs for the current
or most recent batch. Progress and the sanitized latest failure reason
(`issue`) are in memory. Settings and titles persist.

- Send `{action:"settings",enabled:Bool,model:String,instructions:String}` to
  replace the settings and cancel pending work. Enter a provider model ID
  (1–180 UTF-16 units without whitespace), independently of the chat picker.
  Instructions are optional in content, up to 1000 UTF-16 units. Use the
  empty string for the default style.
- If `canTest` is true, send `{action:"test"}` to try the saved model and
  style with one fixed example, even if automatic naming is off. This
  consumes one request, does not read chat history, does not write a title
  or reset counters, and returns an additional `sample` string. No fallback
  is accepted for this check. A busy worker returns 409. A failed model
  check returns 422 with a sanitized message. The check times out after
  24 seconds to stay within the client's request timeout.
- Send `{action:"organize"}` to fill up to 50 missing or fallback titles,
  or `{action:"organize",id:UUID}` to regenerate a particular chat title
  and up to 49 of its visible generated image titles. Explicit requests
  work even when automatic naming is off. Poll GET for completion and
  refresh the library. A busy queue or ineligible target returns 409.
  Dot, archived chats and running chats are skipped. Manual chat names
  are protected. Legacy chat names are eligible only if they still match
  the original first-message prefix.

When enabled, new chats and generated images are named asynchronously.
The title model receives a short excerpt of the first user request or the
corresponding image prompt and the configured style, without attachments.
Each title can incur a separate model charge. A single worker uses fresh
ephemeral, tool-isolated Codex sessions with a 60-second deadline per title.
Both base and developer instructions are supplied at thread creation.
The turn inherits that thread's read-only policy and model and explicitly
keeps the environment list empty. Missing
isolation support or a failed model request uses a local fallback. Chat
headers can include `titleSource` (`manual`, `auto`, or `fallback`). New titles
use ordinary chat events without changing message history or chat order.

## Library

Library requests require the same paired device authorization as chat. Paired
devices share one library. All responses use `Cache-Control: no-store`.

- `GET /library?filter=recommended&q=…&cursor=…` returns
  `{items:[{id,name,title,created,image,favorite,chatId?}],next?}`.
  IDs, names, titles, optional source chat IDs and the opaque next cursor are
  strings. Both image and favorite are booleans. Creation time is in Unix
  milliseconds. All query parameters are optional. Filters are `recommended`
  (default, most recently added or starred), `favorites`, `images`, and `all`
  (newest first for the latter three). Search accepts up to 150 UTF-16 code
  units and matches literal substrings in file names, displayed titles and conversation titles,
  ignoring ASCII case. Pages contain up to 30 items. Reuse `next` as `cursor`
  with the same search and filter until omitted. Refresh to reflect changes
  made from other devices.
- `GET /library/image?id=…&size=thumb|preview` returns a no-store WebP
  (long edge at most 160 or 1600 pixels, EXIF orientation applied). It checks
  the same visibility and source permissions as the original, even on a cache hit.
  A 415 means the client may try decoding the original, 429 means retry later.
  Generated images prefer their own organized title when available.
- `GET /library/file?id=…` returns up to 12 MiB of raw bytes with
  `Content-Type: application/octet-stream` and `X-Content-Type-Options: nosniff`.
  Only an item ID is accepted. Stored project references are resolved against
  the current project allowlist and file protections on every read. Existing
  image references use Message.media. New non-image project attachments carry
  optional Message.projectFiles entries `{index,projectId,path}` using the same
  zero-based positions in Message.files. Older references lacking a stored path
  have no downloadable copy and return 404. A missing project returns 403.
- `POST /library` returns Ack for one of three JSON payloads.
  `{action:"upload",name,data}` adds a standalone file with canonical Base64
  data up to 12 MiB decoded. The name follows /send rules with no surrounding
  whitespace or control characters. Each upload creates a separate item.
  `{action:"favorite",id,favorite:Bool}` sets or clears a star.
  `{action:"remove",id}` permanently deletes a standalone upload or hides a
  chat item while retaining its source message and file. Repeated removal
  succeeds. Hidden or deleted items return 404 on reads and favorite changes.

Existing and future message attachments are indexed in chat.sqlite without
duplicating file bytes. Deleting a source chat or Dot message removes associated
library entries, including favorites. Standalone uploads remain until removed.
