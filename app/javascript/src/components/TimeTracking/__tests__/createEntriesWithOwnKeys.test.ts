import {
  AxiosError,
  AxiosHeaders,
  type AxiosAdapter,
  type InternalAxiosRequestConfig,
} from "axios";
import { afterEach, describe, expect, it, vi } from "vitest";

import api from "apis/api";
import { createSaveKeys } from "apis/saveKeys";
import { createEntriesWithOwnKeys } from "../createEntriesWithOwnKeys";

vi.mock("StyledComponents", () => ({
  Toastr: { success: vi.fn(), error: vi.fn(), warning: vi.fn() },
}));

vi.mock("utils/runtimeRecovery", () => ({ reportClientError: vi.fn() }));

describe("createEntriesWithOwnKeys for the copy-week action", () => {
  const originalAdapter = api.defaults.adapter;

  afterEach(() => {
    api.defaults.adapter = originalAdapter;
  });

  it("sends each copied entry under its own key", async () => {
    const keys: unknown[] = [];
    const recordingAdapter: AxiosAdapter = (
      config: InternalAxiosRequestConfig
    ) => {
      keys.push(AxiosHeaders.from(config.headers).get("Idempotency-Key"));

      return Promise.resolve({
        config,
        status: 200,
        statusText: "",
        headers: {},
        data: {},
      });
    };
    api.defaults.adapter = recordingAdapter;

    await createEntriesWithOwnKeys([{ n: 1 }, { n: 2 }, { n: 3 }], 4);

    expect(keys).toHaveLength(3);
    expect(new Set(keys).size).toBe(3);
  });

  it("resends a partly failed batch under each row's first key and stores each row once", async () => {
    const sends: { key: unknown; body: string }[] = [];
    const storedBodies = new Map<unknown, string>();
    let failRowTwo = true;
    // Commits every new key once, as the server's receipts do, and loses the
    // answer of the first send of row two.
    const receiptAdapter: AxiosAdapter = (
      config: InternalAxiosRequestConfig
    ) => {
      const key = AxiosHeaders.from(config.headers).get("Idempotency-Key");
      const body = String(config.data);
      sends.push({ key, body });
      if (!storedBodies.has(key)) storedBodies.set(key, body);

      if (failRowTwo && body.includes('"n":2')) {
        failRowTwo = false;
        const response = {
          config,
          status: 503,
          statusText: "",
          headers: {},
          data: {},
        };

        return Promise.reject(
          new AxiosError(
            "Service Unavailable",
            AxiosError.ERR_BAD_RESPONSE,
            config,
            null,
            response
          )
        );
      }

      return Promise.resolve({
        config,
        status: 200,
        statusText: "",
        headers: {},
        data: {},
      });
    };
    api.defaults.adapter = receiptAdapter;
    const saveKeys = createSaveKeys();
    const rows = [{ n: 1 }, { n: 2 }];

    await expect(
      createEntriesWithOwnKeys(rows, 4, saveKeys, "copy-week")
    ).rejects.toThrow();
    await createEntriesWithOwnKeys(rows, 4, saveKeys, "copy-week");

    expect(sends).toHaveLength(4);
    expect(sends[2].key).toBe(sends[0].key);
    expect(sends[3].key).toBe(sends[1].key);
    expect(storedBodies.size).toBe(2);
  });

  it("keeps an unresolved row's key when a refreshed retry leaves out a committed row", async () => {
    const sends: { key: unknown; body: string }[] = [];
    let failRowTwo = true;
    api.defaults.adapter = (config: InternalAxiosRequestConfig) => {
      const key = AxiosHeaders.from(config.headers).get("Idempotency-Key");
      const body = String(config.data);
      sends.push({ key, body });
      if (failRowTwo && body.includes('"n":2')) {
        failRowTwo = false;

        return Promise.reject(
          new AxiosError(
            "Service Unavailable",
            AxiosError.ERR_BAD_RESPONSE,
            config,
            null,
            { config, status: 503, statusText: "", headers: {}, data: {} }
          )
        );
      }

      return Promise.resolve({
        config,
        status: 200,
        statusText: "",
        headers: {},
        data: {},
      });
    };
    const saveKeys = createSaveKeys();

    await expect(
      createEntriesWithOwnKeys([{ n: 1 }, { n: 2 }], 4, saveKeys, "copy-week")
    ).rejects.toThrow();
    // The refresh shows row one stored, so the retry sends only row two.
    await createEntriesWithOwnKeys([{ n: 2 }], 4, saveKeys, "copy-week");

    expect(sends).toHaveLength(3);
    expect(sends[2].body).toBe(sends[1].body);
    expect(sends[2].key).toBe(sends[1].key);
  });

  it("gives a row left out of a completed retry a new key when it is copied again", async () => {
    const sends: { key: unknown; body: string }[] = [];
    let failRowTwo = true;
    api.defaults.adapter = (config: InternalAxiosRequestConfig) => {
      const key = AxiosHeaders.from(config.headers).get("Idempotency-Key");
      const body = String(config.data);
      sends.push({ key, body });
      if (failRowTwo && body.includes('"n":2')) {
        failRowTwo = false;

        return Promise.reject(
          new AxiosError(
            "Service Unavailable",
            AxiosError.ERR_BAD_RESPONSE,
            config,
            null,
            { config, status: 503, statusText: "", headers: {}, data: {} }
          )
        );
      }

      return Promise.resolve({
        config,
        status: 200,
        statusText: "",
        headers: {},
        data: {},
      });
    };
    const saveKeys = createSaveKeys();

    await expect(
      createEntriesWithOwnKeys([{ n: 1 }, { n: 2 }], 4, saveKeys, "copy-week")
    ).rejects.toThrow();
    // The refresh shows row one stored, so the retry sends only row two.
    await createEntriesWithOwnKeys([{ n: 2 }], 4, saveKeys, "copy-week");
    // The user deletes row one's entry and copies the week again: a reused
    // key would replay the deleted entry's answer instead of storing it.
    await createEntriesWithOwnKeys([{ n: 1 }], 4, saveKeys, "copy-week");

    expect(sends).toHaveLength(4);
    expect(sends[3].body).toBe(sends[0].body);
    expect(sends[3].key).not.toBe(sends[0].key);
  });
});
