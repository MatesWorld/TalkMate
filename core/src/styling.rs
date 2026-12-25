//! Automatic styling: the writing style follows the place a user dictates
//! in. Each place counts as one of four categories (Email, Work chat,
//! Personal chat, Everything else), and each category has its own style.
//!
//! A place is an app, or in a browser, a website. Only a website's host name
//! ever names it (`mail.google.com`): never its full address, its title or
//! what it shows.
//!
//! The order a dictation's category is found in:
//! 1. the owner's choice for the website,
//! 2. the owner's choice for the app,
//! 3. TalkMate's guess for the website,
//! 4. TalkMate's guess for the app,
//! 5. Everything else.

use serde::{Deserialize, Serialize};

use crate::{CleanupStyle, WritingFormat};

/// The kind of place a user dictates in.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "snake_case")]
pub enum Category {
    Email,
    WorkChat,
    PersonalChat,
    /// Every place of no known kind. Its style is the Writing style.
    #[default]
    EverythingElse,
}

impl Category {
    /// The name the apps and ServeMate use for it.
    pub fn id(self) -> &'static str {
        match self {
            Self::Email => "email",
            Self::WorkChat => "work_chat",
            Self::PersonalChat => "personal_chat",
            Self::EverythingElse => "everything_else",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        [
            Self::Email,
            Self::WorkChat,
            Self::PersonalChat,
            Self::EverythingElse,
        ]
        .into_iter()
        .find(|category| category.id() == id)
    }
}

/// An app or a website. `id` is `app:` and the app's own identifier,
/// lowercased (a macOS bundle id such as `com.apple.mail`, a Windows program
/// such as `outlook.exe`), or `site:` and a host name.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Place {
    pub id: String,
    /// What the user knows it by: the app's name, or the host name.
    pub name: String,
}

impl Place {
    pub fn app(identifier: &str, name: &str) -> Self {
        Self {
            id: format!("app:{}", identifier.trim().to_ascii_lowercase()),
            name: name.trim().to_string(),
        }
    }

    /// A website by its host name; `None` when `host` is not one.
    pub fn website(host: &str) -> Option<Self> {
        let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
        let valid = !host.is_empty()
            && host.len() <= 253
            && host
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-');
        valid.then(|| Self {
            id: format!("site:{host}"),
            name: host,
        })
    }

    /// The website's host name, when this is a website.
    fn host(&self) -> Option<&str> {
        self.id.strip_prefix("site:")
    }

    /// TalkMate's guess of the place's category; `None` when it does not
    /// know the place.
    pub fn guess(&self) -> Option<Category> {
        match self.host() {
            Some(host) => guess_website(host),
            None => guess_app(&self.id),
        }
    }
}

/// Where a dictation goes: the app, and the website when the app is a
/// browser that showed one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Destination {
    pub app: Place,
    pub website: Option<Place>,
}

impl Destination {
    pub fn new(app: Place) -> Self {
        Self { app, website: None }
    }

    /// Whether the app is a browser, whose website is worth reading.
    pub fn is_browser(&self) -> bool {
        BROWSERS.contains(&self.app.id.as_str())
    }

    /// The destination with the website at `host`, when the app is a
    /// browser. Another app never names a website.
    pub fn with_website(mut self, host: &str) -> Self {
        if self.is_browser() {
            self.website = Place::website(host);
        }
        self
    }

    /// The places, the app first.
    pub fn places(&self) -> impl Iterator<Item = &Place> {
        std::iter::once(&self.app).chain(self.website.iter())
    }

    /// The destination's category. `chosen` is the owner's choice for a
    /// place's id, when there is one.
    pub fn category(&self, chosen: impl Fn(&str) -> Option<Category>) -> Category {
        let website = self.website.as_ref();
        website
            .and_then(|website| chosen(&website.id))
            .or_else(|| chosen(&self.app.id))
            .or_else(|| website.and_then(Place::guess))
            .or_else(|| self.app.guess())
            .unwrap_or_default()
    }
}

/// The style of each category. The default is TalkMate's: Email formal,
/// Work chat semi-formal, Personal chat semi-casual, and Everything else
/// the usual Writing style.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CategoryStyles {
    pub email: CleanupStyle,
    pub work_chat: CleanupStyle,
    pub personal_chat: CleanupStyle,
    /// The Writing style.
    pub everything_else: CleanupStyle,
}

impl Default for CategoryStyles {
    fn default() -> Self {
        Self {
            email: CleanupStyle::Formal,
            work_chat: CleanupStyle::SemiFormal,
            personal_chat: CleanupStyle::SemiCasual,
            everything_else: CleanupStyle::default(),
        }
    }
}

impl CategoryStyles {
    /// How a dictation into a place of `category` is cleaned. Email also
    /// gets the email layout, which cleanup applies only to a dictation into
    /// an empty field (see `cleanup::CleanupSettings::format`).
    pub fn styling(&self, category: Category) -> Styling {
        let style = match category {
            Category::Email => self.email,
            Category::WorkChat => self.work_chat,
            Category::PersonalChat => self.personal_chat,
            Category::EverythingElse => self.everything_else,
        };
        Styling {
            style: style.offered(),
            format: match category {
                Category::Email => WritingFormat::Email,
                _ => WritingFormat::General,
            },
        }
    }
}

/// How one dictation is cleaned: its style, and its layout.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Styling {
    pub style: CleanupStyle,
    pub format: WritingFormat,
}

/// The browsers, by their app ids.
const BROWSERS: &[&str] = &[
    // macOS
    "app:com.apple.safari",
    "app:com.apple.safaritechnologypreview",
    "app:com.google.chrome",
    "app:com.google.chrome.beta",
    "app:com.microsoft.edgemac",
    "app:org.mozilla.firefox",
    "app:com.brave.browser",
    "app:com.operasoftware.opera",
    "app:com.vivaldi.vivaldi",
    "app:company.thebrowser.browser",
    "app:company.thebrowser.dia",
    "app:org.chromium.chromium",
    // Windows
    "app:chrome.exe",
    "app:msedge.exe",
    "app:firefox.exe",
    "app:brave.exe",
    "app:opera.exe",
    "app:vivaldi.exe",
    "app:arc.exe",
];

fn guess_app(id: &str) -> Option<Category> {
    use Category::*;
    Some(match id {
        "app:com.apple.mail"
        | "app:com.microsoft.outlook"
        | "app:org.mozilla.thunderbird"
        | "app:com.readdle.smartemail-mac"
        | "app:com.readdle.sparkdesktop"
        | "app:com.superhuman.electron"
        | "app:outlook.exe"
        | "app:olk.exe"
        | "app:thunderbird.exe" => Email,
        "app:com.tinyspeck.slackmacgap"
        | "app:com.microsoft.teams2"
        | "app:com.microsoft.teams"
        | "app:slack.exe"
        | "app:ms-teams.exe"
        | "app:teams.exe" => WorkChat,
        "app:com.apple.mobilesms"
        | "app:com.apple.ichat"
        | "app:net.whatsapp.whatsapp"
        | "app:org.whispersystems.signal-desktop"
        | "app:ru.keepcoder.telegram"
        | "app:org.telegram.desktop"
        | "app:com.hnc.discord"
        | "app:whatsapp.exe"
        | "app:signal.exe"
        | "app:telegram.exe"
        | "app:discord.exe" => PersonalChat,
        _ => return None,
    })
}

/// The websites TalkMate knows, by domain. A domain also covers the hosts
/// below it: `slack.com` is `yourcompany.slack.com` too. The longest domain
/// that covers a host decides.
const WEBSITES: &[(&str, Category)] = &[
    ("mail.google.com", Category::Email),
    ("outlook.live.com", Category::Email),
    ("outlook.office.com", Category::Email),
    ("outlook.office365.com", Category::Email),
    ("mail.yahoo.com", Category::Email),
    ("mail.proton.me", Category::Email),
    ("fastmail.com", Category::Email),
    ("app.hey.com", Category::Email),
    ("mail.zoho.com", Category::Email),
    ("slack.com", Category::WorkChat),
    ("teams.microsoft.com", Category::WorkChat),
    ("teams.live.com", Category::WorkChat),
    ("teams.cloud.microsoft", Category::WorkChat),
    ("chat.google.com", Category::WorkChat),
    ("web.whatsapp.com", Category::PersonalChat),
    ("web.telegram.org", Category::PersonalChat),
    ("discord.com", Category::PersonalChat),
    ("messenger.com", Category::PersonalChat),
];

fn guess_website(host: &str) -> Option<Category> {
    WEBSITES
        .iter()
        .filter(|(domain, _)| {
            host == *domain
                || host
                    .strip_suffix(domain)
                    .is_some_and(|below| below.ends_with('.'))
        })
        .max_by_key(|(domain, _)| domain.len())
        .map(|(_, category)| *category)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Category::*;

    fn browser(host: &str) -> Destination {
        Destination::new(Place::app("chrome.exe", "Google Chrome")).with_website(host)
    }

    #[test]
    fn talkmate_guesses_known_apps_and_websites() {
        for (identifier, expected) in [
            ("com.apple.mail", Some(Email)),
            ("OUTLOOK.EXE", Some(Email)),
            ("slack.exe", Some(WorkChat)),
            ("com.apple.MobileSMS", Some(PersonalChat)),
            ("com.apple.Notes", None),
            ("unknown.exe", None),
        ] {
            assert_eq!(Place::app(identifier, "").guess(), expected, "{identifier}");
        }
        for (host, expected) in [
            ("mail.google.com", Some(Email)),
            ("MAIL.GOOGLE.COM.", Some(Email)),
            // A workspace below a service counts as the service.
            ("yourcompany.slack.com", Some(WorkChat)),
            ("app.slack.com", Some(WorkChat)),
            ("slack.com", Some(WorkChat)),
            ("web.whatsapp.com", Some(PersonalChat)),
            ("docs.google.com", None),
            // A look-alike is not the service.
            ("notslack.com", None),
            ("mail.google.com.evil.example", None),
        ] {
            assert_eq!(Place::website(host).unwrap().guess(), expected, "{host}");
        }
    }

    #[test]
    fn only_a_browser_names_a_website_and_only_by_its_host() {
        assert_eq!(
            browser("mail.google.com").website,
            Some(Place {
                id: "site:mail.google.com".into(),
                name: "mail.google.com".into(),
            })
        );
        let notes = Destination::new(Place::app("notepad.exe", "Notepad"));
        assert_eq!(notes.with_website("mail.google.com").website, None);
        for host in ["", "mail.google.com/inbox", "a b", "user@host"] {
            assert_eq!(Place::website(host), None, "{host}");
        }
    }

    #[test]
    fn a_choice_comes_before_a_guess_and_a_website_before_its_browser() {
        let gmail = browser("mail.google.com");
        let none = |_: &str| None;
        assert_eq!(gmail.category(none), Email);
        // The owner's choice for the browser comes before the website's guess.
        let browser_chosen = |id: &str| (id == "app:chrome.exe").then_some(EverythingElse);
        assert_eq!(gmail.category(browser_chosen), EverythingElse);
        // The website's own choice comes before the browser's.
        let both = |id: &str| match id {
            "site:mail.google.com" => Some(PersonalChat),
            "app:chrome.exe" => Some(WorkChat),
            _ => None,
        };
        assert_eq!(gmail.category(both), PersonalChat);
        // A browser on a website TalkMate does not know: the browser's own.
        assert_eq!(
            browser("example.com").category(browser_chosen),
            EverythingElse
        );
        assert_eq!(browser("example.com").category(none), EverythingElse);
    }

    #[test]
    fn each_category_has_its_style_and_email_its_layout() {
        let styles = CategoryStyles {
            everything_else: CleanupStyle::Formal,
            ..CategoryStyles::default()
        };
        assert_eq!(
            styles.styling(Email),
            Styling {
                style: CleanupStyle::Formal,
                format: WritingFormat::Email
            }
        );
        assert_eq!(
            styles.styling(PersonalChat),
            Styling {
                style: CleanupStyle::SemiCasual,
                format: WritingFormat::General
            }
        );
        assert_eq!(styles.styling(EverythingElse).style, CleanupStyle::Formal);
        // The old lowest style is no choice: it cleans as semi-casual.
        let old = CategoryStyles {
            work_chat: CleanupStyle::Casual,
            ..CategoryStyles::default()
        };
        assert_eq!(old.styling(WorkChat).style, CleanupStyle::SemiCasual);
    }

    #[test]
    fn a_category_is_named_as_the_apps_and_servemate_name_it() {
        for category in [Email, WorkChat, PersonalChat, EverythingElse] {
            assert_eq!(Category::from_id(category.id()), Some(category));
            assert_eq!(
                serde_json::to_value(category).unwrap(),
                serde_json::json!(category.id())
            );
        }
        assert_eq!(Category::from_id("other"), None);
    }
}
