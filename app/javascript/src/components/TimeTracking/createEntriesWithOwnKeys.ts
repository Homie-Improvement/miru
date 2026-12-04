import { timesheetEntryApi } from "apis/api";
import { createSaveKeys, saveSignature, type SaveKeys } from "apis/saveKeys";

// A row is named by its own values and by how many identical rows come before
// it, never by its position in the batch alone: a retry of a refreshed batch
// leaves out rows that already committed, which would shift the positions of
// the rest and give them new keys.
const rowDraftIds = (batchId: string, signatures: string[]) => {
  const seen = new Map<string, number>();

  return signatures.map(signature => {
    const occurrence = seen.get(signature) ?? 0;
    seen.set(signature, occurrence + 1);

    return `${batchId}:${occurrence}:${signature}`;
  });
};

// Creates each entry in its own request under its own key. One key shared by
// several creates would make the server replay the first create's answer, or
// refuse the others as a reused key, so later entries would be lost.
//
// Every row's key is held until the whole batch succeeds. A retry of a batch
// that partly failed then resends each row under its first key, so the rows
// that already committed are replayed instead of stored twice.
export const createEntriesWithOwnKeys = async (
  payloads: unknown[],
  userId?: string | number,
  saveKeys: SaveKeys = createSaveKeys(),
  batchId = "batch"
) => {
  const signatures = payloads.map(payload =>
    saveSignature({ payload, userId })
  );
  const draftIds = rowDraftIds(batchId, signatures);
  const keys = draftIds.map((draftId, index) =>
    saveKeys.keyFor(draftId, signatures[index])
  );

  const answers = await Promise.all(
    payloads.map((payload, index) =>
      timesheetEntryApi.create(payload, keys[index], userId)
    )
  );

  draftIds.forEach((draftId, index) => saveKeys.settle(draftId, keys[index]));

  return answers;
};
