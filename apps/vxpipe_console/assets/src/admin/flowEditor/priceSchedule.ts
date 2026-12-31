// A price has one ordinary pair of token rates and at most one other pair.
// Dates use inclusive starts and exclusive ends. Recurring periods use UTC.
export type TokenPrices = {
  input_per_million_tokens?: number;
  output_per_million_tokens?: number;
};

export type PricePeriod = {
  from?: string;
  until?: string;
  weekdays?: string[];
  hours?: string[][];
  except_holiday?: string;
  month_days?: number[];
};

export type PriceSchedule = "variable" | { period: PricePeriod; rates: TokenPrices };
export type ScheduleDetails = {
  lines: { label: string; price: string }[];
  timing: string;
};

const dateFormat = new Intl.DateTimeFormat("en-US", { month: "short", day: "numeric", year: "numeric", timeZone: "UTC" });
const list = new Intl.ListFormat("en-US");
const regions = new Intl.DisplayNames("en-US", { type: "region" });

export function priceDate(day: string) {
  return dateFormat.format(new Date(day + "T00:00:00Z"));
}

function ordinal(day: number) {
  const suffix = day >= 11 && day <= 13 ? "th" : ["th", "st", "nd", "rd"][day % 10] ?? "th";
  return day + suffix;
}

function recurringTime(period: PricePeriod, peak: boolean) {
  const days = period.weekdays?.map(day => day[0].toUpperCase() + day.slice(1));
  const weekdays = days?.join() === "Mon,Tue,Wed,Thu,Fri" ? "Mon–Fri" : days && list.format(days);
  const monthly = period.month_days && list.format(period.month_days.map(ordinal)) + " of each month";
  const hours = period.hours && list.format(period.hours.map(([start, end]) => start + "–" + end));
  const exceptions = period.except_holiday ? "\nExcept public holidays in " + regions.of(period.except_holiday) : "";
  const label = peak ? (hours ? "Peak hours" : "Peak days") : "Scheduled rate";
  const daysLabel = [weekdays, monthly].filter(Boolean).join(", ");
  const timing = [daysLabel, hours].filter(Boolean).join("\n");
  return label + " · " + timing + (hours ? " UTC" : " (UTC)") + exceptions;
}

export function scheduleDetails(period: PricePeriod, base: string, other: string, peak = false): ScheduleDetails {
  const line = (label: string, price: string) => ({ label, price });
  const change = period.from ?? period.until;
  if (change) {
    const date = priceDate(change);
    return {
      lines: [line("Before " + date, period.from ? base : other), line("From " + date, period.from ? other : base)],
      timing: "Prices change at 00:00 UTC",
    };
  }
  return {
    lines: [line(peak ? "Off-peak rate" : "Standard", base), line(peak ? "Peak rate" : "Scheduled", other)],
    timing: recurringTime(period, peak),
  };
}
