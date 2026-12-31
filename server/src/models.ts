import type {ModelOption} from './types.js';
import {z} from 'zod';

const field = (x: unknown) => typeof x === 'string' ? x : '';
const unique = (values: string[]) => [...new Set(values.filter(Boolean))];

/** Read only public picker fields. Never forward the raw config, origins or provider. */
export function modelCatalog(rows: Record<string,unknown>[], configuredModel: string, effort: string): ModelOption[] {
  const catalog = new Map<string, ModelOption>();
  let catalogDefault = '';
  let configured = configuredModel;
  for(const row of rows) {
    const id = field(row.model) || field(row.id);
    if (!id || row.hidden === true) continue;
    if (configuredModel && row.id === configuredModel) configured = id;
    const item = catalog.get(id) ?? {id, efforts: []};
    const levels = Array.isArray(row.supportedReasoningEfforts)
      ? row.supportedReasoningEfforts.map(x => field(typeof x === 'string' ? x : x?.reasoningEffort)) : [];
    item.efforts = unique([...item.efforts,...levels]);
    if (field(row.displayName)) item.displayName = field(row.displayName);
    if (field(row.defaultReasoningEffort)) item.defaultEffort = field(row.defaultReasoningEffort);
    if (row.isDefault === true) catalogDefault = id;
    catalog.set(id,item);
  }
  const id = configured || catalogDefault;
  if (id) {
    // A relay can configure a model not present in the built-in catalog.
    const current = catalog.get(id) ?? {id, efforts: []};
    current.isDefault = true;
    if (effort) current.defaultEffort = effort;
    catalog.set(id,current);
  }
  return [...catalog.values()];
}

const schema = z.record(z.string().min(1).max(180),z.array(z.string().min(1).max(32)));
export function effortFallback(source: string | undefined): Map<string, string[]> {
  if (!source?.trim()) return new Map();
  try {
    return new Map(Object.entries(schema.parse(JSON.parse(source))));
  } catch {
    throw Error('DOTCHAT_MODEL_EFFORTS 必须是模型 ID 到推理强度数组的 JSON 对象');
  }
}

export function picker(catalog: ModelOption[], allowlist: string[], fallback: Map<string,string[]>): ModelOption[] {
  const index = new Map(catalog.map(model => [model.id,model]));
  const ids = unique(allowlist.length ? allowlist : [...index.keys(), ...fallback.keys()]);
  return ids.map(id => {
    const item = index.get(id) ?? {id, efforts: []};
    const levels = item.efforts.length ? item.efforts : fallback.get(id) ?? [];
    return {...item, efforts: unique(levels)};
  });
}
