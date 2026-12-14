// A server-sent event stream that survives flaky connections: it reconnects when the
// browser reports an error, when the host's 15-second heartbeat goes quiet (a phone
// waking from sleep often holds a dead connection), when the page becomes visible
// again and when the network comes back. Each reconnect starts with a fresh snapshot
// from the host, so nothing is lost while the connection was down.

export interface StreamHandlers {
  [event: string]: (data: any) => void;
}

const QUIET_MS = 40_000;

export function openStream(
  url: string,
  handlers: StreamHandlers,
  onState?: (connected: boolean) => void,
  onWake?: () => void,
): () => void {
  let es: EventSource | undefined;
  let lastEvent = Date.now();
  let closed = false;
  let retry: ReturnType<typeof setTimeout> | undefined;
  let backoff = 2000;

  const connect = () => {
    if (closed) return;
    es?.close();
    es = new EventSource(url);
    lastEvent = Date.now();
    es.onopen = () => {
      lastEvent = Date.now();
      backoff = 2000;
      onState?.(true);
    };
    es.onerror = () => {
      onState?.(false);
      // EventSource retries by itself, but not after a refusal (e.g. 403/404): back off then.
      if (es?.readyState === EventSource.CLOSED) {
        clearTimeout(retry);
        retry = setTimeout(connect, backoff);
        backoff = Math.min(backoff * 2, 60_000);
      }
    };
    for (const [name, fn] of [...Object.entries(handlers), ['ping', () => {}] as const]) {
      es.addEventListener(name, (e) => {
        lastEvent = Date.now();
        onState?.(true);
        const data = (e as MessageEvent).data;
        fn(data ? JSON.parse(data) : undefined);
      });
    }
  };

  const watchdog = setInterval(() => {
    if (Date.now() - lastEvent > QUIET_MS) {
      onState?.(false);
      connect();
    }
  }, 5000);
  const wake = () => {
    if (document.visibilityState === 'visible') {
      onWake?.();
      if (Date.now() - lastEvent > 20_000) connect();
    }
  };
  const online = () => {
    onWake?.();
    connect();
  };
  document.addEventListener('visibilitychange', wake);
  addEventListener('online', online);
  connect();

  return () => {
    closed = true;
    clearInterval(watchdog);
    clearTimeout(retry);
    document.removeEventListener('visibilitychange', wake);
    removeEventListener('online', online);
    es?.close();
  };
}
