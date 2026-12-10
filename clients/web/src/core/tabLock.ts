// Only one tab may own the encrypted store at a time. The tab that owns it
// holds a Web Lock for as long as it lives. A second tab asks with
// `ifAvailable`; if it is told no, it shows "Miisiij is open in another tab"
// and can take over with `steal`, which makes the first tab's lock request
// fail with an AbortError so that tab can close its engine.

const NAME = "miisiij-store-owner";

export function acquireTabLock(steal: boolean, onLost: () => void): Promise<boolean> {
  if (!("locks" in navigator)) return Promise.resolve(true);
  return new Promise<boolean>((resolve) => {
    navigator.locks
      .request(NAME, steal ? { steal: true } : { ifAvailable: true }, async (lock) => {
        if (!lock) {
          resolve(false);
          return;
        }
        resolve(true);
        // Hold the lock until the tab closes or another tab steals it.
        await new Promise<never>(() => undefined);
      })
      .catch((e: unknown) => {
        if ((e as Error)?.name === "AbortError") onLost();
      });
  });
}
