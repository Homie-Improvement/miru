import { timesheetEntryApi } from "apis/api";
import { createSaveKeys, saveSignature, type SaveKeys } from "apis/saveKeys";

const rowDraftId = (batchId: string, index: number) => `${batchId}:${index}`;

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
  const answers = await Promise.all(
    payloads.map((payload, index) =>
      timesheetEntryApi.create(
        payload,
        saveKeys.keyFor(
          rowDraftId(batchId, index),
          saveSignature({ payload, userId })
        ),
        userId
      )
    )
  );

  payloads.forEach((_payload, index) =>
    saveKeys.settle(rowDraftId(batchId, index))
  );

  return answers;
};
