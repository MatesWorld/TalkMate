import type { ReactNode } from "react";
import { useTranslation } from "react-i18next";
import picnic from "@/assets/onboarding/picnic.webp";

/** The three rounds: a message, an email and a list. */
export const ROUNDS = ["question", "email", "list"] as const;
export type Round = (typeof ROUNDS)[number];

/* The app names, and the names of the people in the examples, as in the
   examples' own speech. */
const SENDER = "Maya";
const RECIPIENT = "Jordan";

function SlackLogo() {
  const arm = (rotate: number, fill: string) => (
    <g transform={`rotate(${rotate} 16 16)`} fill={fill}>
      <rect x="1" y="9" width="14" height="6" rx="3" />
      <path d="M15 7h-3a3 3 0 1 1 3-3Z" />
    </g>
  );
  return (
    <svg viewBox="0 0 32 32" className="setup-logo" aria-hidden="true">
      {arm(0, "#36c5f0")}
      {arm(90, "#2eb67d")}
      {arm(180, "#ecb22e")}
      {arm(270, "#e01e5a")}
    </svg>
  );
}

function GmailLogo() {
  return (
    <svg viewBox="0 0 32 24" className="setup-logo" aria-hidden="true">
      <path fill="#4285f4" d="M0 5v17q0 2 2 2h5V9" />
      <path fill="#34a853" d="M32 5v17q0 2-2 2h-5V9" />
      <path fill="#ea4335" d="M7 2.5 16 9.4 25 2.5v8.3l-9 6.8-9-6.8" />
      <path fill="#c5221f" d="M0 5.5V3.2A3.2 3.2 0 0 1 5.2.9L7 2.5v8.3" />
      <path fill="#fbbc04" d="M32 5.5V3.2A3.2 3.2 0 0 0 26.8.9L25 2.5v8.3" />
    </svg>
  );
}

function NotionLogo() {
  return (
    <svg viewBox="0 0 32 34" className="setup-logo" aria-hidden="true">
      <path
        d="M1 3 23 1l8 5v24L8 33l-7-6Z"
        fill="#fff"
        stroke="black"
        strokeLinejoin="round"
        strokeWidth="2"
      />
      <path
        d="M1 3 8 8l23-2M8 8v25"
        stroke="black"
        strokeWidth="2"
        fill="none"
      />
      <path d="M1 3 8 8v25l-7-6zm10 10 5-.7 8 11v-11l-2-.1v-1.3l6-.6v1.4l-1.7.5v15.4l-3 .6-8.6-12V27l2 .2v1.2l-6 .6v-1.4l1.7-.5V14.6l-1.4-.2Z" />
    </svg>
  );
}

const APPS: Record<Round, { name: string; logo: ReactNode }> = {
  question: { name: "Slack", logo: <SlackLogo /> },
  email: { name: "Gmail", logo: <GmailLogo /> },
  list: { name: "Notion", logo: <NotionLogo /> },
};

/**
 * A simple stand-in for the app each round writes in: what the user replies
 * to, and the writing area (`children`).
 */
export function PracticeWindow({
  round,
  children,
}: {
  round: Round;
  children: ReactNode;
}) {
  const { t } = useTranslation();
  const key = `onboarding.setup.practice.examples.${round}`;
  const app = APPS[round];
  return (
    <section className="setup-app" data-app={round} aria-label={app.name}>
      <div className="setup-chrome" aria-hidden="true">
        {app.logo}
        {app.name}
      </div>
      <div className="setup-inside">
        {round === "question" && (
          <div className="setup-incoming">
            <div className="setup-portrait" aria-hidden="true">
              <img src={picnic} alt="" draggable={false} />
            </div>
            <div>
              <b>{SENDER}</b>
              <div>{t(`${key}.message`)}</div>
            </div>
          </div>
        )}
        {round === "email" && (
          <div className="setup-envelope">
            <div>
              <span>{t(`${key}.to`)}</span> {RECIPIENT}
            </div>
            <div>
              <span>{t(`${key}.subjectLabel`)}</span> {t(`${key}.subject`)}
            </div>
          </div>
        )}
        {round === "list" && (
          <div className="setup-page-title">{t(`${key}.title`)}</div>
        )}
        {children}
      </div>
    </section>
  );
}
