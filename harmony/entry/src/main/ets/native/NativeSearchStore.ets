import { util } from '@kit.ArkTS';
import { asset } from '@kit.AssetStoreKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  emptyNativeSearchProfiles, NATIVE_SEARCH_PROVIDERS, NativeExternalProvider, nativeExternalProvider,
  NativeSearchCredential, nativeSearchEndpoint, NativeSearchProfiles, NativeSearchProvider, validNativeSearchKey,
} from './NativeSearchTools';

// Keep the address and key in one atomic, provider-specific Asset Store record. No search
// configuration is added to the account, chat settings, export codec or diagnostic objects.
const SELECTED = 'nuwa_search_selected';
const PREFIX = 'nuwa_search_credential_';
const NOT_FOUND = 24000002;

async function readSecret(alias: string): Promise<string> {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto(alias));
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  try {
    const records = await asset.query(query);
    if (!records.length) return '';
    const secret = records[0].get(asset.Tag.SECRET);
    if (!(secret instanceof Uint8Array)) throw new Error('storage');
    return util.TextDecoder.create('utf-8').decodeToString(secret);
  } catch (error) {
    if ((error as BusinessError).code === NOT_FOUND) return '';
    throw new Error('storage');
  }
}

async function writeSecret(alias: string, value: string): Promise<void> {
  const encoder = new util.TextEncoder();
  const name = encoder.encodeInto(alias);
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, name);
  if (!value) {
    try {
      await asset.remove(query);
    } catch (error) {
      if ((error as BusinessError).code !== NOT_FOUND) throw new Error('storage');
    }
    return;
  }
  const secret = encoder.encodeInto(value);
  if (secret.byteLength > 1024) throw new Error('size');
  const attributes: asset.AssetMap = new Map();
  attributes.set(asset.Tag.SECRET, secret);
  try {
    await asset.update(query, attributes);
  } catch (error) {
    if ((error as BusinessError).code !== NOT_FOUND) throw new Error('storage');
    attributes.set(asset.Tag.ALIAS, name);
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    try {
      await asset.add(attributes);
    } catch {
      throw new Error('storage');
    }
  }
}

async function readCredential(provider: NativeExternalProvider): Promise<NativeSearchCredential | undefined> {
  const value = await readSecret(PREFIX + provider);
  if (!value) return undefined;
  const item = JSON.parse(value) as NativeSearchCredential;
  if (!item || item.provider !== provider || typeof item.endpoint !== 'string' || !item.endpoint ||
    item.endpoint !== nativeSearchEndpoint(provider, item.endpoint) || typeof item.apiKey !== 'string' ||
    !validNativeSearchKey(item.apiKey, provider)) throw new Error('configuration');
  return item;
}

async function readProfiles(): Promise<NativeSearchProfiles> {
  const profiles = emptyNativeSearchProfiles();
  const choice = await readSecret(SELECTED);
  if (choice && choice !== 'native') {
    const selected = nativeExternalProvider(choice);
    if (!selected) throw new Error('configuration');
    profiles.selected = selected;
  }
  for (const provider of NATIVE_SEARCH_PROVIDERS) {
    if (provider === 'native') continue;
    const saved = await readCredential(provider);
    if (!saved) continue;
    profiles.configured.push(provider);
    if (provider === 'custom') {
      profiles.customEndpoint = saved.endpoint;
      profiles.customHasKey = !!saved.apiKey;
    }
  }
  return profiles;
}

export class NativeSearchStore {
  private pending: Promise<void> = Promise.resolve();

  private enqueue<T>(action: () => Promise<T>): Promise<T> {
    const result = this.pending.then<T>(action);
    this.pending = result.then((): void => {}, (): void => {});
    return result;
  }

  profiles(): Promise<NativeSearchProfiles> {
    return this.enqueue<NativeSearchProfiles>(readProfiles);
  }

  credential(provider: NativeExternalProvider, customEndpoint: string): Promise<NativeSearchCredential> {
    return this.enqueue<NativeSearchCredential>(async (): Promise<NativeSearchCredential> => {
      const saved = await readCredential(provider);
      if (!saved || saved.endpoint !== nativeSearchEndpoint(provider, customEndpoint)) throw new Error('configuration');
      return saved;
    });
  }

  select(provider: NativeSearchProvider, customEndpoint: string, newKey: string): Promise<NativeSearchProfiles> {
    return this.enqueue<NativeSearchProfiles>(async (): Promise<NativeSearchProfiles> => {
      if (provider !== 'native') {
        const endpoint = nativeSearchEndpoint(provider, customEndpoint);
        if (!endpoint) throw new Error('endpoint');
        const previous = await readCredential(provider);
        // Never forward a key to an edited URL, even when only the path changed.
        const key = newKey.trim() || (previous?.endpoint === endpoint ? previous.apiKey : '');
        if (!validNativeSearchKey(key, provider)) throw new Error('key');
        const record: NativeSearchCredential = { provider, endpoint, apiKey: key };
        if (previous?.endpoint !== endpoint || previous.apiKey !== key) {
          await writeSecret(PREFIX + provider, JSON.stringify(record));
        }
      }
      await writeSecret(SELECTED, provider);
      return readProfiles();
    });
  }

  forget(provider: NativeExternalProvider): Promise<NativeSearchProfiles> {
    return this.enqueue<NativeSearchProfiles>(async (): Promise<NativeSearchProfiles> => {
      if (await readSecret(SELECTED) === provider) await writeSecret(SELECTED, 'native');
      await writeSecret(PREFIX + provider, '');
      return readProfiles();
    });
  }

  clear(): Promise<void> {
    return this.enqueue<void>(async (): Promise<void> => {
      const removals: Promise<void>[] = [writeSecret(SELECTED, '')];
      for (const provider of NATIVE_SEARCH_PROVIDERS) {
        if (provider !== 'native') removals.push(writeSecret(PREFIX + provider, ''));
      }
      const results = await Promise.allSettled(removals);
      if (results.some((result: PromiseSettledResult<void>): boolean => result.status === 'rejected')) {
        throw new Error('storage');
      }
    });
  }
}
