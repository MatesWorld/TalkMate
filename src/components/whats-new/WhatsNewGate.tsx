import { useEffect, useState } from "react";
import { getVersion } from "@tauri-apps/api/app";
import { create } from "zustand";
import { useSettings } from "../../hooks/useSettings";
import { useAiModelsStore } from "../../stores/aiModelsStore";
import { UPDATE_SETUP_VERSIONS } from "../update-setup/UpdateSetupGate";
import {
  findTourToShow,
  latestTour,
  TOURS,
  type Tour,
  type Tours,
} from "./tours";
import { WhatsNewModal } from "./WhatsNewModal";

/** The installed version: undefined until the app reports it, null when it
 * can't. */
function useAppVersion() {
  const [version, setVersion] = useState<string | null>();
  useEffect(() => {
    let cancelled = false;
    getVersion()
      .catch((error) => {
        console.error("Failed to read the version for What's New:", error);
        return null;
      })
      .then((installed) => {
        if (!cancelled) setVersion(installed);
      });
    return () => {
      cancelled = true;
    };
  }, []);
  return version;
}

/** Whether Help asked for What's New. The gate opens it, so there is only
 * ever one window. */
const useAsked = create(() => ({ asked: false }));
export const openWhatsNew = () => useAsked.setState({ asked: true });

const NONE: string[] = [];

/** Opens What's New by itself: for the newer models the models' list online
 * offers for the ones in use, and for the latest tour after an update, until
 * each is seen. Models come first and need no update. A release that opens
 * update setup shows no tour. Another computer's models are that computer's
 * to change, so they are not offered. It waits until the main window is
 * `revealed` with nothing else over it, such as update setup. `tours` and
 * `setupVersions` stand in for tests. */
export function WhatsNewGate({
  revealed,
  tours = TOURS,
  setupVersions = UPDATE_SETUP_VERSIONS,
}: {
  revealed: boolean;
  tours?: Tours;
  setupVersions?: readonly string[];
}) {
  const { settings, isLoading } = useSettings();
  const version = useAppVersion();
  const asked = useAsked((state) => state.asked);
  const offered = useAiModelsStore(({ status }) =>
    status && !status.linked && !status.unreachable
      ? (status.new_models ?? NONE)
      : NONE,
  );
  const [shown, setShown] = useState<{
    tour: Tour | null;
    models: string[];
  } | null>(null);
  // What was closed stays closed while that saves.
  const [closed, setClosed] = useState<string[]>([]);

  const ready = !isLoading && !!settings && version !== undefined;
  const models = offered.filter((id) => !closed.includes(id));
  const unseen =
    ready &&
    version &&
    settings.show_whats_new_on_update &&
    !setupVersions.includes(version)
      ? findTourToShow(
          {
            currentVersion: version,
            lastSeenVersion: settings.whats_new_last_seen_version ?? "",
          },
          tours,
        )
      : null;
  const news = unseen && !closed.includes(unseen.version) ? unseen : null;

  if (!shown) {
    const tour = asked && version ? latestTour(version, tours) : news;
    if ((asked || (revealed && ready)) && (tour || models.length > 0))
      setShown({ tour, models });
  } else if (models.some((id) => !shown.models.includes(id))) {
    // Offered while the window is open: another page, not another window.
    setShown({
      ...shown,
      models: [...new Set([...shown.models, ...models])],
    });
  }

  if (!shown) return null;
  return (
    <WhatsNewModal
      {...shown}
      onClose={() => {
        useAsked.setState({ asked: false });
        setClosed([
          ...closed,
          ...shown.models,
          ...(shown.tour ? [shown.tour.version] : []),
        ]);
        setShown(null);
      }}
    />
  );
}

/** Whether Help › What's new has a tour to open: one at or below the
 * installed version, seen or not. */
export function useHasTour(tours: Tours = TOURS) {
  const version = useAppVersion();
  return !!version && latestTour(version, tours) !== null;
}
