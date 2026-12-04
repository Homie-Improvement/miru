import { useRef } from "react";

import { newIdempotencyKey, type IdempotencyKey } from "./idempotency";

// A save whose answer was lost may still have committed on the server. When
// the user clicks Save again with the same values, the request must carry the
// key of the first try, so the server replays that answer instead of storing
// a second entry. A key is held per draft, one logical save such as one form,
// one timer or one entry's edit, and is dropped once that save succeeds, so
// the next save of the same values is stored as a new entry.
//
// The held key stays random (see idempotency.ts). The signature only decides
// whether a click repeats the held save: when the values changed, the click
// is a different save and gets a new key. Keys live in memory only, so a key
// never outlives the page or reaches another user or company.
export type SaveKeys = {
  keyFor: (draftId: string, signature: string) => IdempotencyKey;
  settle: (draftId: string, key: IdempotencyKey) => void;
};

type HeldKey = { signature: string; key: IdempotencyKey };

export const createSaveKeys = (): SaveKeys => {
  const held = new Map<string, HeldKey>();

  return {
    keyFor: (draftId, signature) => {
      const current = held.get(draftId);
      if (current?.signature === signature) return current.key;

      const key = newIdempotencyKey();
      held.set(draftId, { signature, key });

      return key;
    },
    // Only the key that succeeded is dropped: a late success of an earlier
    // save must not drop the key a newer, edited save of the draft holds.
    settle: (draftId, key) => {
      if (held.get(draftId)?.key === key) held.delete(draftId);
    },
  };
};

const sortedKeys = (value: unknown): unknown => {
  if (Array.isArray(value)) return value.map(sortedKeys);

  if (value === null || typeof value !== "object") return value;

  const entries: [string, unknown][] = Object.entries(value);

  return Object.fromEntries(
    entries
      .sort(([left], [right]) => (left < right ? -1 : 1))
      .map(([key, item]) => [key, sortedKeys(item)])
  );
};

// The same values give the same signature whatever order their keys were
// written in.
export const saveSignature = (values: unknown): string =>
  JSON.stringify(sortedKeys(values)) ?? "";

type Answer = { status: number };

const isSuccess = ({ status }: Answer) => status >= 200 && status < 300;

// Sends one save under its draft's held key and drops the key once the save
// succeeds. A failed or thrown save keeps the key for the next click. The
// caller gets the request's own promise back, so it reads the answer with
// the request's type; the key is dropped before the caller's await resumes.
export const sendWithHeldKey = <Sent extends Promise<Answer>>(
  saveKeys: SaveKeys,
  draftId: string,
  values: unknown,
  send: (key: IdempotencyKey) => Sent
): Sent => {
  const key = saveKeys.keyFor(draftId, saveSignature(values));
  const sent = send(key);
  sent.then(
    answer => {
      if (isSuccess(answer)) saveKeys.settle(draftId, key);
    },
    () => {
      // The caller handles the failure; the key stays held for its resend.
    }
  );

  return sent;
};

// One holder for the lifetime of the mounted component.
export const useSaveKeys = (): SaveKeys => {
  const holder = useRef<SaveKeys | null>(null);
  if (holder.current === null) holder.current = createSaveKeys();

  return holder.current;
};
