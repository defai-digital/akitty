const IDLE_MS = 10 * 60 * 1000;

export function createScreenLock() {
  let live = false;
  // Opening the page counts, so a phone that only watches does not sleep within seconds.
  let lastActivity = Date.now();
  let held: WakeLockSentinel | undefined;
  let busy = false;
  let generation = 0;
  let idleTimer: ReturnType<typeof setTimeout> | undefined;

  const wanted = (): boolean =>
    live && document.visibilityState === 'visible' && Date.now() - lastActivity < IDLE_MS;

  // Serialize requests and releases, including a hide/show during an outstanding request.
  const sync = async (): Promise<void> => {
    if (busy) return;
    if (held?.released) held = undefined;
    if (wanted() === Boolean(held)) return;
    const releasing = held;
    busy = true;
    const attempt = generation;
    try {
      if (releasing) {
        await releasing.release();
        held = undefined;
        return;
      }
      const lock = await navigator.wakeLock?.request('screen');
      if (!lock || lock.released) return;
      if (attempt !== generation || !wanted()) {
        await lock.release();
        return;
      }
      held = lock;
      lock.addEventListener('release', () => {
        if (held === lock) held = undefined;
      }, { once: true });
    } catch {
      // A browser can refuse a screen lock even in a visible, secure page.
    } finally {
      busy = false;
      if ((releasing || attempt !== generation) && wanted() && !held) refresh();
    }
  };

  const refresh = (): void => {
    if (!wanted()) {
      generation++;
      if (idleTimer !== undefined) clearTimeout(idleTimer);
      idleTimer = undefined;
    } else if (idleTimer === undefined) {
      idleTimer = setTimeout(() => {
        idleTimer = undefined;
        refresh();
      }, Math.min(IDLE_MS, lastActivity + IDLE_MS - Date.now()));
    }
    void sync();
  };
  const interact = (): void => {
    const now = Date.now();
    const wasIdle = now - lastActivity >= IDLE_MS;
    lastActivity = now;
    // The existing timeout checks the latest timestamp and rearms itself if needed.
    if (live && wasIdle) refresh();
  };
  // Coming back to the page counts as using it.
  const events = ['pointerdown', 'pointermove', 'pointerup', 'keydown', 'keyup', 'visibilitychange'];
  for (const event of events) document.addEventListener(event, interact, true);

  return {
    live(value: boolean) {
      live = value;
      refresh();
    },
    refresh,
    dispose() {
      live = false;
      refresh();
      for (const event of events) document.removeEventListener(event, interact, true);
    },
  };
}
