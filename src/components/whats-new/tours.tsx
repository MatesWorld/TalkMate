import type { ComponentType } from "react";
import backdropHome from "@/assets/backdrops/backdrop-home.png";
import { DrawSketch } from "./illustrations";

/** One card of a tour: a picture of what changed, a title and a line. */
export interface TourCard {
  /** Translation keys, under `whatsNew`, for every language. */
  title: string;
  detail: string;
  /** A photo from `src/assets/backdrops/`, dimmed behind the picture. */
  backdrop: string;
  /** Drawn in cream over the backdrop. */
  Illustration: ComponentType;
}

/** Releases and the cards of their tours. */
export type Tours = Readonly<Record<string, readonly TourCard[]>>;

/** What's New: each release's tour, by version. A release that opens update
 * setup (`UPDATE_SETUP_VERSIONS`) has no tour, which `bun run check:rules`
 * checks. */
export const TOURS: Tours = {
  "1.0.58": [
    {
      title: "whatsNew.v1_0_58.draw.title",
      detail: "whatsNew.v1_0_58.draw.detail",
      backdrop: backdropHome,
      Illustration: DrawSketch,
    },
  ],
};

export interface Tour {
  version: string;
  cards: readonly TourCard[];
}

const parseVersion = (version: string): [number, number, number] | null => {
  if (typeof version !== "string") return null;
  const match = version
    .trim()
    .replace(/^v/i, "")
    .match(/^(\d+)\.(\d+)\.(\d+)/);
  return match ? [Number(match[1]), Number(match[2]), Number(match[3])] : null;
};

const compareVersions = (a: string, b: string) => {
  const parsedA = parseVersion(a);
  const parsedB = parseVersion(b);
  if (!parsedA || !parsedB) return 0;
  for (let index = 0; index < parsedA.length; index += 1) {
    if (parsedA[index] !== parsedB[index])
      return parsedA[index] - parsedB[index];
  }
  return 0;
};

/** The newest tour at or below the installed version. The Help menu opens
 * it, seen or not. */
export const latestTour = (
  currentVersion: string,
  tours: Tours = TOURS,
): Tour | null => {
  if (!parseVersion(currentVersion)) return null;
  const version = Object.keys(tours)
    .filter((version) => parseVersion(version) && tours[version].length > 0)
    .filter((version) => compareVersions(version, currentVersion) <= 0)
    .sort((a, b) => compareVersions(b, a))[0];
  return version ? { version, cards: tours[version] } : null;
};

/** Whether `version` is newer than the last one seen. */
export const isUnseen = (version: string, lastSeenVersion: string) =>
  !parseVersion(lastSeenVersion) ||
  compareVersions(version, lastSeenVersion) > 0;

/** The tour that opens by itself after an update: the latest one, if it's
 * newer than the last one seen. */
export const findTourToShow = (
  {
    currentVersion,
    lastSeenVersion,
  }: { currentVersion: string; lastSeenVersion: string },
  tours: Tours = TOURS,
): Tour | null => {
  const tour = latestTour(currentVersion, tours);
  return tour && isUnseen(tour.version, lastSeenVersion) ? tour : null;
};
