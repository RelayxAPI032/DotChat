# DotChat API
HTTPS JSON. Authorization Bearer device token except GET /health, POST /pair {code} -> {token}. POST /logout returns Ack {ok:true}. Errors include message.
All timestamps are integer milliseconds. All ids strings. Swift records in ios/DotChat/Models.swift mirror these objects.
- GET /state -> {projects:[Project],chats:[Chat]} includes fixed id "dots". GET /models -> [ModelOption].
- GET /messages?id=chatId&before=optionalMessageId -> {messages:[Message],more:Bool,seq:Int} ascending, latest 50.
- POST /send {id:chatId,requestId:UUID,text,model,effort,mode,projectId,attachments:[{name,path?,data?}]} -> Ack. Client generates chat UUID on first send. Empty projectId uses isolated chat directory. mode read-only or workspace-write. Attachments use project-relative path or base64 data, max 12 MiB combined. Request ID doubles as user message ID.
- POST /chat {id,title?,pinned?,archived?,delete?,projectId?} -> Ack. POST /stop {id} -> Ack. POST /approve {id,approvalId,allow:Bool} -> Ack.
- GET /search?q= -> [Chat]. GET /history -> [{id,title,projectId}]. POST /import {id} -> Chat.
- WSS /events gives full JSON frames {seq:Int,type,chatId?,message?,messageId?,text?,chat?}. type ready means refresh /state and latest messages. chat replaces header, delete removes chat, message upserts full record, delta appends text for messageId. Ignore frames <= snapshot seq. HTTP snapshot on reconnect.
- GET /files and /file with projectId,path for listing or download. POST /file with projectId,path,action and optional data,destination,overwrite,expectedModified.
- POST /steer {id,messageId,text} targets the in-flight assistant message and forwards a text-only turn/steer to Codex. A changed turn returns 409.
- GET /dots and /dots/proposal?id=, POST /dots/profile, /dots/task, /dots/forget and /dots/confirm. Scheduled tasks use the Dots chat.
