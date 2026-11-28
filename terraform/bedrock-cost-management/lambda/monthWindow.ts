// Returns the time range of the current calendar month (UTC) so the rate
// limiter can query month-to-date token usage from CloudWatch.

export interface MonthWindow {
  startTime: string; // ISO 8601, first instant of the current UTC month
  endTime: string; // ISO 8601, now
}

export function getMonthWindow(now: Date): MonthWindow {
  const start = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1));
  return { startTime: start.toISOString(), endTime: now.toISOString() };
}

export const handler = async (): Promise<MonthWindow> => getMonthWindow(new Date());
