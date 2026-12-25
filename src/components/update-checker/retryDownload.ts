/** The updater returns native errors as text. Only known transport failures
 * qualify; installation, signature and permissions errors must not retry. */
export function isTemporaryDownloadError(error: unknown): boolean {
  const message = String(error);
  if (
    /cancel|certificate|signature|checksum|permission|disk|space|installation|failed to install/i.test(
      message,
    )
  )
    return false;
  return (
    /(?:status(?:\s+(?:server|client)\s+error)?[:\s(]+)(?:408|429|5\d\d)\b/i.test(
      message,
    ) ||
    /error sending request|error decoding response body|timed out|timeout|connection (?:reset|refused|closed)|network connection.*lost/i.test(
      message,
    )
  );
}

export async function retryDownload<T>(
  operation: () => Promise<T>,
  onRetry: (error: unknown, attempt: number) => void,
  wait: (ms: number) => Promise<void> = (ms) =>
    new Promise((resolve) => setTimeout(resolve, ms)),
): Promise<T> {
  for (let attempt = 1; ; attempt++) {
    try {
      return await operation();
    } catch (error) {
      if (attempt === 3 || !isTemporaryDownloadError(error)) throw error;
      onRetry(error, attempt);
      await wait(attempt * 1000);
    }
  }
}
