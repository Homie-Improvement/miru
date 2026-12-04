import { afterEach, describe, expect, it, vi } from "vitest";

import type { IdempotencyKey } from "apis/idempotency";
import {
  createSaveKeys,
  saveSignature,
  sendWithHeldKey,
  type SaveKeys,
} from "apis/saveKeys";

type StubAnswer = { status: number };

// Stands in for the server: a key it has already committed replays that
// commit's answer and changes nothing, as a stored receipt does. A send made
// with answerLost commits but its answer is lost, so the client sees a 503
// thrown.
const receiptServer = () => {
  const receipts = new Map<IdempotencyKey, unknown>();
  const stored: { value: unknown } = { value: null };
  const sentKeys: IdempotencyKey[] = [];

  const send =
    (values: unknown, answerLost: boolean) =>
    (key: IdempotencyKey): Promise<StubAnswer> => {
      sentKeys.push(key);
      if (!receipts.has(key)) {
        receipts.set(key, values);
        stored.value = values;
      }

      if (answerLost) return Promise.reject(new Error("503"));

      return Promise.resolve({ status: 200 });
    };

  return { send, stored, sentKeys };
};

const savedThrough = async (
  saveKeys: SaveKeys,
  draftId: string,
  values: unknown,
  send: (key: IdempotencyKey) => Promise<StubAnswer>
) => {
  try {
    await sendWithHeldKey(saveKeys, draftId, values, send);
  } catch {
    // A failed save keeps its key; the next click is what the test checks.
  }
};

describe("held save keys", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("resends a save whose answer was lost under the same key", async () => {
    const saveKeys = createSaveKeys();
    const server = receiptServer();
    const values = { duration: 30 };

    await savedThrough(saveKeys, "create", values, server.send(values, true));
    await savedThrough(saveKeys, "create", values, server.send(values, false));

    expect(server.sentKeys).toHaveLength(2);
    expect(server.sentKeys[1]).toBe(server.sentKeys[0]);
  });

  it("gives an edit a new key once a different edit succeeded, so the edit is stored", async () => {
    const saveKeys = createSaveKeys();
    const server = receiptServer();
    const valuesA = { duration: 30 };
    const valuesB = { duration: 60 };

    const saveUpdate = (values: unknown, answerLost: boolean) =>
      savedThrough(
        saveKeys,
        "update:7",
        values,
        server.send(values, answerLost)
      );

    await saveUpdate(valuesA, true);
    await saveUpdate(valuesB, false);
    await saveUpdate(valuesA, false);

    expect(new Set(server.sentKeys).size).toBe(3);
    expect(server.stored.value).toEqual(valuesA);
  });

  it("gives the next save of the same values a new key after a success", async () => {
    const saveKeys = createSaveKeys();
    const server = receiptServer();
    const values = { duration: 30 };

    await savedThrough(saveKeys, "create", values, server.send(values, false));
    await savedThrough(saveKeys, "create", values, server.send(values, false));

    expect(server.sentKeys[1]).not.toBe(server.sentKeys[0]);
  });

  it("gives a failed save a new key when its values are edited before the next click", async () => {
    const saveKeys = createSaveKeys();
    const server = receiptServer();

    await savedThrough(
      saveKeys,
      "create",
      { duration: 30 },
      server.send({ duration: 30 }, true)
    );

    await savedThrough(
      saveKeys,
      "create",
      { duration: 45 },
      server.send({ duration: 45 }, false)
    );

    expect(server.sentKeys[1]).not.toBe(server.sentKeys[0]);
  });

  it("keeps an edited save's key when an earlier save of the draft succeeds late", () => {
    const saveKeys = createSaveKeys();
    const keyA = saveKeys.keyFor("create", saveSignature({ duration: 30 }));
    const keyB = saveKeys.keyFor("create", saveSignature({ duration: 45 }));

    saveKeys.settle("create", keyA);

    expect(saveKeys.keyFor("create", saveSignature({ duration: 45 }))).toBe(
      keyB
    );
  });

  it("gives two drafts with identical values different keys", () => {
    const saveKeys = createSaveKeys();
    const signature = saveSignature({ duration: 30, note: "same" });

    expect(saveKeys.keyFor("timer:a", signature)).not.toBe(
      saveKeys.keyFor("timer:b", signature)
    );
  });

  it("reads the same values as the same save whatever their key order", () => {
    expect(saveSignature({ a: 1, b: { c: 2, d: 3 } })).toBe(
      saveSignature({ b: { d: 3, c: 2 }, a: 1 })
    );
  });

  it("never writes a held key to browser storage", async () => {
    // localStorage and sessionStorage share this prototype.
    const setItem = vi.spyOn(
      Object.getPrototypeOf(window.localStorage),
      "setItem"
    );
    const saveKeys = createSaveKeys();
    const server = receiptServer();
    const values = { duration: 30 };

    await savedThrough(saveKeys, "create", values, server.send(values, true));

    expect(setItem).not.toHaveBeenCalled();
  });
});
