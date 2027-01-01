// Only fixed, actionable messages cross the API boundary. Upstream errors can
// contain full URLs, authorization headers or excerpts of private conversations.
const messages = {
  isolation: '无法使用独立标题模型。请检查服务器的 Codex CLI 是否支持隔离的临时会话，并更新 DotChat 后端。',
  model: '所选标题模型不可用或服务返回了不同的模型，请核对模型 ID 和访问权限。',
  auth: '模型服务认证失败，请检查服务器上 Codex 的登录和服务商配置。',
  quota: '标题模型额度不足或请求过于频繁，请检查额度或稍后重试。',
  timeout: '标题模型响应超时，请检查服务连接或改用响应更快的模型。',
  format: '模型没有返回可用的单行标题，请检查标题提示词或更换模型。',
  start: '无法启动 Codex，请检查服务器上的安装路径与执行权限。',
  permissions: '无法建立只读标题会话，请检查服务器的工作目录和沙箱权限。',
  service: '标题服务请求失败，请检查服务器的 Codex 版本、模型连接和配置。',
  storage: '标题未能保存，请检查服务器的数据库和存储空间。',
};

export class TitleError extends Error {
  constructor(readonly kind: keyof typeof messages) { super(messages[kind]); }
}

export function titleIssue(error: unknown): string {
  if (error instanceof TitleError) return messages[error.kind];
  const message = error instanceof Error ? error.message : '';
  if ((error instanceof Error && error.name === 'TimeoutError') || message === 'Codex 响应超时') return messages.timeout;
  switch (message) {
    case '模型额度不足或请求过于频繁': return messages.quota;
    case '请检查服务器上的 Codex 认证配置': return messages.auth;
    case '当前服务不支持所选模型': return messages.model;
    case '无法启动 Codex，请检查安装和执行权限': return messages.start;
    case '请检查服务器上的 Codex 沙箱和工作目录权限': return messages.permissions;
    default: return messages.service;
  }
}
