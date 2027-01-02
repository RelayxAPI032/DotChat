export type Mode = 'read-only' | 'workspace-write';
export interface ModelOption {
 id:string; efforts:string[]; isDefault?:boolean; defaultEffort?:string; displayName?:string;
}
export interface Connector {
 id:string; name:string; description:string; isAccessible:boolean; isEnabled:boolean; installUrl?:string;
}
export interface TitleInput {
 kind:'chat'|'image'; model:string; instructions:string; text:string;
}
export interface RunInput {
 id:string; threadId?:string; cwd:string; mode:Mode; model?:string; effort?:string;
 prompt:string; images:string[]; instructions?:string;
 connector?:Pick<Connector,"id"|"name">;
 finalOnly?:boolean;
 pageSummary?:boolean;
}
export type EngineEvent =
 | {type:'thread';threadId:string}
 | {type:'delta'|'diff'|'tool';text:string}
 | {type:'approval';id:string;text:string}
 | {type:'visit';url:string;title?:string;excerpt?:string}
 | {type:'usage';text:string};
export interface CodexEngine {
 title?(input:TitleInput, signal:AbortSignal):Promise<string>;
 run(input:RunInput, emit:(event:EngineEvent)=>void):Promise<void>;
 interrupt(id:string):Promise<void>;
 steer(id:string,text:string):Promise<void>;
 approve(id:string, approvalId:string, allow:boolean):Promise<void>;
 models():Promise<ModelOption[]>;
 apps?():Promise<Connector[]>;
 history():Promise<{id:string;title:string;cwd:string}[]>;
 read(threadId:string):Promise<{role:string;text:string}[]>;
 close():void;
}
