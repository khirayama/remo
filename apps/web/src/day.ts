/** The local calendar day of a moment, as "YYYY-MM-DD". */
export function dateKey(value: string | number | Date): string {
  const date = value instanceof Date ? value : new Date(value);
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, "0");
  const day = String(date.getDate()).padStart(2, "0");
  return `${year}-${month}-${day}`;
}

/** The first millisecond of a local day and of the day after it. */
export function dayRange(day: string): { from: number; to: number } {
  const start = new Date(`${day}T00:00:00`);
  const end = new Date(start);
  end.setDate(end.getDate() + 1);
  return { from: start.getTime(), to: end.getTime() };
}

/** [day] moved by whole calendar days. */
export function shiftDay(day: string, days: number): string {
  const date = new Date(`${day}T00:00:00`);
  date.setDate(date.getDate() + days);
  return dateKey(date);
}

/** The seven days of the Sunday-first week [day] is in. */
export function weekDays(day: string): string[] {
  const sunday = shiftDay(day, -new Date(`${day}T00:00:00`).getDay());
  return Array.from({ length: 7 }, (_, index) => shiftDay(sunday, index));
}
