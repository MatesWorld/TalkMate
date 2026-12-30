//! Context Awareness picks spelling hints and a short conversation excerpt
//! from the active window. The app chooses which models can use each.

use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;

use regex::{Captures, Regex};

use super::is_common_word;
use crate::recognition::{RecognitionTerm, MINIMUM_TERM_LENGTH};

/// The most terms one window adds, so a full page cannot crowd the speech
/// model's prompt.
pub const MAXIMUM_TERMS: usize = 24;

/// A common word at the start of a dictation can be capitalized simply
/// because the recognizer started a new sentence.
pub fn protects_initial(term: &RecognitionTerm) -> bool {
    !term.shown || !is_common_word(&term.text)
}
const LONGEST_TERM: usize = 32;
/// Longer words in capitals are headings and warnings, not acronyms.
const LONGEST_ACRONYM: usize = 6;
/// Words windows show as buttons and code tags, not names, wherever they
/// stand and in any capitals. Personal Vocabulary may still save them.
const NOT_NAMES: [&str; 5] = ["retry", "snooze", "toggle", "todo", "fixme"];

/// Generic UI control, software component and particle endings that appear in
/// PascalCase labels or identifiers ("UserSettings", "PullRequest", "SignIn"),
/// not product brands.
const UI_SUFFIXES: &str = "\
    profile settings preferences window sidebar panel menu toolbar header footer button \
    dialog modal popup toast banner badge tab page view screen field input label list item \
    row column table card form icon image state store config service manager handler \
    controller model provider session context result error warning status action event \
    layout theme style message messages draft drafts mode request response text timeout \
    in out up down off on to do by at of for only";

/// Words that commonly combine into PascalCase UI labels or code names when
/// every part is generic ("EditProfile", "AppSettings", "DarkMode").
const UI_PARTS: &str = "\
    app apps main dark light custom default sidebar edit new send open close save delete \
    create update select check search filter sort pull push log sign pop drop shut \
    read write load run start stop";

fn is_brand_part(part: &str) -> bool {
    let mut chars = part.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !first.is_uppercase() || part.chars().count() < 2 {
        return false;
    }
    // Either TitleCase ("Talk", "Mate") or an uppercase acronym ("AI", "GPT").
    chars.clone().all(char::is_lowercase) || chars.all(char::is_uppercase)
}

/// A mixed-case PascalCase brand of two or more clean parts ("TalkMate",
/// "GitHub", "OpenAI"), never an ordinary dictionary word, shift-key slip,
/// or UI/code compound ("HeLlo", "ONboarding", "AppSettings", "SignIn").
pub(super) fn compound_brand(word: &str) -> bool {
    if !word.starts_with(char::is_uppercase)
        || !word.chars().all(char::is_alphabetic)
        || !word.chars().any(char::is_lowercase)
        || is_common_word(word)
        || NOT_NAMES.iter().any(|name| word.eq_ignore_ascii_case(name))
    {
        return false;
    }
    let parts: Vec<&str> = capital_parts(word).collect();
    if parts.len() < 2 || !parts.iter().all(|part| is_brand_part(part)) {
        return false;
    }
    if parts
        .last()
        .is_some_and(|last| is_listed(last, &[UI_SUFFIXES]))
    {
        return false;
    }
    !parts
        .iter()
        .all(|part| is_not_person(part) || is_listed(part, &[UI_SUFFIXES, UI_PARTS]))
}

/// The terms `text` shows that `saved` does not hold: the most frequent
/// first, then the first shown. A saved term or misspelling keeps its saved
/// spelling, whatever the window shows.
pub fn screen_terms(text: &str, saved: &[RecognitionTerm]) -> Vec<RecognitionTerm> {
    let mut shown: Vec<(&str, usize)> = Vec::new();
    let mut places: HashMap<String, usize> = HashMap::new();
    for word in text.lines().flat_map(line_terms) {
        match places.get(&word.to_lowercase()) {
            Some(&place) => shown[place].1 += 1,
            None => {
                places.insert(word.to_lowercase(), shown.len());
                shown.push((word, 1));
            }
        }
    }
    for term in saved {
        for spelling in std::iter::once(&term.text).chain(&term.aliases) {
            if let Some(&place) = places.get(&spelling.to_lowercase()) {
                shown[place].1 = 0;
            }
        }
    }
    // A stable sort: words shown as often stay in the order they were shown.
    shown.sort_by_key(|&(_, times)| std::cmp::Reverse(times));
    shown
        .into_iter()
        .filter(|&(_, times)| times > 0)
        .take(MAXIMUM_TERMS)
        .map(|(word, _)| RecognitionTerm {
            shown: true,
            ..RecognitionTerm::new(word)
        })
        .collect()
}

/// The terms one line of a window shows. A brand or an acronym is a term
/// wherever it stands. A word with only a first capital is one inside a
/// sentence alone: a label ("Toggle Sidebar") and the start of a sentence
/// are capitalized too, and as a term the word would take that capital
/// wherever it is spoken.
fn line_terms(line: &str) -> impl Iterator<Item = &str> {
    let sentence = line
        .split(|c: char| !c.is_alphanumeric())
        .any(|word| word.starts_with(char::is_lowercase));
    let mut first = true;
    line.split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .filter(move |word| {
            // `word` is a slice of `line`, so its address says where it is.
            let start = word.as_ptr() as usize - line.as_ptr() as usize;
            let opens = std::mem::take(&mut first)
                || line[..start]
                    .trim_end_matches(|c: char| !c.is_alphanumeric() && !".!?:".contains(c))
                    .ends_with(['.', '!', '?', ':']);
            match kind(word) {
                Some(Kind::Marked | Kind::Acronym) => true,
                Some(Kind::Capitalized) => sentence && !opens,
                None => false,
            }
        })
}

enum Kind {
    /// All capitals: an acronym.
    Acronym,
    /// Capitals after the first letter and lowercase letters: a brand.
    Marked,
    /// A first capital alone.
    Capitalized,
}

/// What `word` is, when it reads as a name, a brand or an acronym. Its
/// capitals say so: a plain lowercase word is ordinary text.
fn kind(word: &str) -> Option<Kind> {
    let length = word.chars().count();
    let letters = word.chars().filter(|c| c.is_alphabetic()).count();
    if !(MINIMUM_TERM_LENGTH..=LONGEST_TERM).contains(&length)
        || !word.starts_with(char::is_alphabetic)
        // A version or a model number ("Qwen3"), not an identifier or a size.
        || letters < MINIMUM_TERM_LENGTH
        || length - letters > 1
    {
        return None;
    }
    let capitals = word.chars().filter(|c| c.is_uppercase()).count();
    // A common word stays one in any capitals: a heading, emphasis or a
    // slip of the shift key ("THE", "yOU", "HeLlo", "HomePage").
    if capitals == 0
        || is_common_word(word)
        || NOT_NAMES.iter().any(|name| word.eq_ignore_ascii_case(name))
    {
        return None;
    }
    if capitals == letters {
        return (length <= LONGEST_ACRONYM).then_some(Kind::Acronym);
    }
    if capitals == 1 && word.starts_with(char::is_uppercase) {
        return Some(Kind::Capitalized);
    }
    if word.starts_with(char::is_uppercase) {
        return compound_brand(word).then_some(Kind::Marked);
    }
    // Lowercase-start camelCase identifiers (such as "getKubernetesPod") need
    // at least two parts and one genuinely uncommon non-UI part.
    (capital_parts(word).nth(1).is_some()
        && !capital_parts(word)
            .all(|part| is_common_word(part) || is_listed(part, &[UI_SUFFIXES, UI_PARTS])))
    .then_some(Kind::Marked)
}

/// `word` split before each capital that follows a lowercase letter or a
/// digit: "getUser" is "get" and "User", "NVIDIA" is one part.
fn capital_parts(word: &str) -> impl Iterator<Item = &str> {
    let mut starts = vec![0];
    let mut previous = None;
    for (at, c) in word.char_indices() {
        if c.is_uppercase() && previous.is_some_and(|p: char| !p.is_uppercase()) {
            starts.push(at);
        }
        previous = Some(c);
    }
    let ends: Vec<usize> = starts[1..].iter().copied().chain([word.len()]).collect();
    starts
        .into_iter()
        .zip(ends)
        .map(move |(start, end)| &word[start..end])
}

// Context Awareness: the same terms, read with what the text around them
// says, and the conversation a capable cleanup model reads.

/// The longest conversation excerpt, in characters.
pub const EXCERPT_LENGTH: usize = 1500;
/// A longer line is cut, so one pasted page cannot fill the excerpt.
const LONGEST_LINE: usize = 280;

/// The terms a dictation's context shows that `saved` does not hold, the
/// likeliest to be spoken first:
/// 1. the people in the conversation: senders, recipients, the person a
///    chat's header names, and whoever a greeting or an @ addresses;
/// 2. the other terms near the cursor;
/// 3. code names and file names;
/// 4. the other terms the window shows.
///
/// `near_cursor` is the text around the cursor, `window` the rest the
/// window shows. A common word ("Alex", "Sarah") names a person only with
/// evidence: one place that only a person stands, or two weaker ones (a
/// header alone and a line that opens "Alex:"). A saved term or
/// misspelling keeps its saved spelling, as in [`screen_terms`].
pub fn context_terms(
    near_cursor: &str,
    window: &str,
    saved: &[RecognitionTerm],
) -> Vec<RecognitionTerm> {
    let mut found = Found::default();
    for (text, near) in [(near_cursor, true), (window, false)] {
        // Filter before selection too. Otherwise a password with mixed
        // capitals could survive as a spelling even in a redacted excerpt.
        let text = redact(text);
        found.people(&text, near);
        for line in text.lines() {
            let code = code_terms(line);
            // "README" is part of "README.md".
            for word in line_terms(line).filter(|word| !code.iter().any(|name| name.contains(word)))
            {
                let seen = found.add(word, near);
                seen.listed = true;
                seen.prose = true;
            }
            // Ordinary words can also be product names. Require a product
            // reference, e.g. "the Linear integration", before admitting one.
            for product in PRODUCT.captures_iter(line) {
                let word = &product[1];
                if is_name(word) && is_common_word(word) {
                    let seen = found.add(word, near);
                    seen.listed = true;
                    seen.prose = true;
                }
            }
            for word in code {
                let seen = found.add(word, near);
                seen.listed = true;
                seen.code = true;
            }
        }
    }
    // A person the text near the cursor names, even in a common word ("ask
    // Alex"), is the likeliest to be spoken.
    for seen in found
        .terms
        .iter_mut()
        .filter(|seen| seen.near == 0 && seen.person())
    {
        seen.near = near_cursor
            .split(|c: char| !c.is_alphanumeric())
            .filter(|word| *word == seen.spelling)
            .count();
    }
    let saved: HashSet<String> = saved
        .iter()
        .flat_map(|term| std::iter::once(&term.text).chain(&term.aliases))
        .map(|spelling| spelling.to_lowercase())
        .collect();
    let mut kept: Vec<Seen> = found
        .terms
        .into_iter()
        .filter(|seen| {
            (seen.listed || seen.person())
                && (MINIMUM_TERM_LENGTH..=LONGEST_TERM).contains(&seen.spelling.chars().count())
                && !saved.contains(&seen.spelling.to_lowercase())
                && !is_listed(&seen.spelling, &[CALENDAR])
        })
        .collect();
    // A stable sort: terms that tie stay in the order they were shown.
    kept.sort_by_key(|seen| {
        (
            !seen.person(),
            seen.near == 0,
            !seen.code,
            std::cmp::Reverse(3 * seen.near + seen.window),
        )
    });
    kept.into_iter()
        .take(MAXIMUM_TERMS)
        .map(|seen| RecognitionTerm {
            shown: true,
            code: seen.code && !seen.prose,
            ..RecognitionTerm::new(seen.spelling)
        })
        .collect()
}

/// The conversation around the cursor, for a cleanup model that can read
/// it: at most [`EXCERPT_LENGTH`] characters of `window`, the lines just
/// before the draft first. It leaves out timestamps, placeholders, button
/// rows and the draft itself, and hides passwords, keys, codes and card
/// numbers. Empty when the window shows nothing else.
pub fn conversation_excerpt(near_cursor: &str, window: &str) -> String {
    let near_cursor = redact(near_cursor);
    let window = redact(window);
    let draft = plain(&near_cursor);
    let draft_lines: HashSet<String> = near_cursor.lines().map(plain).collect();
    let in_draft = |line: &str| {
        let line = plain(line);
        draft_lines.contains(&line)
            || (line.chars().count() >= 16 && draft.contains(&line))
            || (draft.chars().count() >= 8 && line.contains(&draft))
    };
    // Where the draft shows in the window, if it does.
    let mut anchor = None;
    let mut lines: Vec<String> = Vec::new();
    for line in window.lines().map(str::trim) {
        if line.is_empty() || is_noise(line) {
            continue;
        }
        if !draft.is_empty() && in_draft(line) {
            anchor.get_or_insert(lines.len());
            continue;
        }
        lines.push(shorten(line));
    }
    // The nearest lines before the draft first, then those after it; a line
    // shown again is kept once, where it is nearest.
    let anchor = anchor.unwrap_or(lines.len());
    let mut chosen = vec![false; lines.len()];
    let mut kept = HashSet::new();
    let mut length = 0;
    for at in (0..anchor).rev().chain(anchor..lines.len()) {
        let cost = lines[at].chars().count() + 1;
        if length + cost > EXCERPT_LENGTH + 1 {
            break;
        }
        if kept.insert(&lines[at]) {
            chosen[at] = true;
            length += cost;
        }
    }
    lines
        .iter()
        .zip(chosen)
        .filter(|&(_, chosen)| chosen)
        .map(|(line, _)| line.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

/// Keep the accessible conversation first and fill the remaining space
/// with lines only the screen image supplied. Both excerpts are filtered.
pub fn append_excerpt(conversation: &mut String, extra: &str) {
    let mut left = EXCERPT_LENGTH.saturating_sub(conversation.chars().count());
    for line in extra.lines() {
        let cost = line.chars().count() + usize::from(!conversation.is_empty());
        if cost <= left && !conversation.lines().any(|known| known == line) {
            if !conversation.is_empty() {
                conversation.push('\n');
            }
            conversation.push_str(line);
            left -= cost;
        }
    }
}

#[derive(Default)]
struct Found {
    terms: Vec<Seen>,
    places: HashMap<String, usize>,
}

struct Seen {
    spelling: String,
    near: usize,
    window: usize,
    /// Found by the rules for names, brands, acronyms or code.
    listed: bool,
    code: bool,
    prose: bool,
    /// Places that only a person stands: a sender with a time, a recipient,
    /// a greeting, an @, a header naming someone, a signature.
    sure: bool,
    /// Lines that open with the name and a colon.
    sender: usize,
    /// A line that is the name alone.
    header: bool,
}

/// Where a name stands, and so how sure it is a person.
#[derive(Clone, Copy)]
enum Place {
    Sure,
    Sender,
    Header,
}

impl Seen {
    /// Whether the evidence names a person. An uncommon word needs less of
    /// it than a common one, which is a word as often as a name.
    fn person(&self) -> bool {
        self.sure
            || self.sender + usize::from(self.header) >= 2
            || (self.sender > 0 && !is_common_word(&self.spelling))
    }
}

impl Found {
    fn add(&mut self, word: &str, near: bool) -> &mut Seen {
        let terms = &mut self.terms;
        let place = *self.places.entry(word.to_lowercase()).or_insert_with(|| {
            terms.push(Seen {
                spelling: word.to_string(),
                near: 0,
                window: 0,
                listed: false,
                code: false,
                prose: false,
                sure: false,
                sender: 0,
                header: false,
            });
            terms.len() - 1
        });
        let seen = &mut self.terms[place];
        if near {
            seen.near += 1;
        } else {
            seen.window += 1;
        }
        seen
    }

    fn person(&mut self, names: &[&str], near: bool, place: Place) {
        for name in names {
            let seen = self.add(name, near);
            match place {
                Place::Sure => seen.sure = true,
                Place::Sender => seen.sender += 1,
                Place::Header => seen.header = true,
            }
        }
    }

    /// Records the people `text` names, from where each name stands.
    fn people(&mut self, text: &str, near: bool) {
        let lines: Vec<&str> = text.lines().map(str::trim).collect();
        for (at, line) in lines.iter().enumerate() {
            let line = line.trim_start_matches(['-', '•', '*', '>', ' ']);
            let (timed, line) = match TIME_PREFIX.find(line) {
                Some(prefix) => (true, &line[prefix.end()..]),
                None => (false, line),
            };
            // "To: Sarah Chen <sarah@example.com>, Alex"
            if let Some(list) = ADDRESS_LIST.captures(line) {
                for part in list[1].split([',', ';']) {
                    let part = EMAIL.replace_all(part, "");
                    let (names, rest) = leading_names(part.trim());
                    if rest.trim().is_empty() {
                        self.person(&names, near, Place::Sure);
                    }
                }
                continue;
            }
            let (names, rest) = leading_names(line);
            let mut body = line;
            if !names.is_empty() {
                let next = lines.get(at + 1).copied().unwrap_or("");
                let previous = at.checked_sub(1).map_or("", |p| lines[p]);
                if let Some(said) = rest
                    .strip_prefix(':')
                    .filter(|said| !said.trim().is_empty())
                {
                    // "Sarah: are you in?", or after a time, "[10:42] Sarah: …".
                    let place = if timed { Place::Sure } else { Place::Sender };
                    self.person(&names, near, place);
                    body = said.trim_start();
                } else if starts_with_time(rest) {
                    // "Sarah Chen 10:42 AM", "Alex · 2m".
                    self.person(&names, near, Place::Sure);
                } else if rest.trim_matches(|c: char| !c.is_alphanumeric()).is_empty() {
                    // A line that is a name alone: a chat's header, or a
                    // signature. A full name with an uncommon word, a time
                    // or status below, or a sign-off above make it sure.
                    let sure = SIGN_OFF.is_match(previous)
                        || starts_with_time(next)
                        || STATUS.is_match(next)
                        || (names.len() == 1
                            && !is_common_word(names[0])
                            && next.split_whitespace().count() >= 3
                            && next.chars().any(char::is_lowercase))
                        || (names.len() > 1 && names.iter().any(|name| !is_common_word(name)));
                    let place = if sure { Place::Sure } else { Place::Header };
                    self.person(&names, near, place);
                }
            }
            // "Hi Sarah," "Thanks Alex!"
            if let Some(greeting) = GREETING.find(body) {
                let (names, _) = leading_names(&body[greeting.end()..]);
                self.person(&names, near, Place::Sure);
            }
            for verb in ADDRESSEE.find_iter(body) {
                let (names, _) = leading_names(&body[verb.end()..]);
                // An uncommon name in a sentence is already a term.
                // This extra cue admits a common one such as "Alex".
                if names.first().is_some_and(|name| is_common_word(name)) {
                    self.person(&names, near, Place::Sure);
                }
            }
            // "@Priyanka Sharma"
            for (at, _) in line.match_indices('@') {
                if !line[..at].ends_with(char::is_alphanumeric) {
                    let (names, _) = leading_names(&line[at + 1..]);
                    self.person(&names, near, Place::Sure);
                }
            }
            // "Sarah Chen <sarah@example.com> wrote:", "Alex is typing"
            for verb in WROTE.find_iter(line) {
                let before = EMAIL.replace_all(&line[..verb.start()], "");
                let names = trailing_names(&before);
                self.person(&names, near, Place::Sure);
            }
        }
    }
}

/// Words that open a line or follow a greeting without naming anyone.
const NOT_PEOPLE: &str = "\
    a an the and or but if so of in on at to for with from by as is are was be not no yes \
    ok okay i you we they he she it me my our your this that these there here what when \
    where who why how just please also re fwd fw hi hey hello dear thanks thank cheers \
    best regards morning afternoon evening night all team everyone everybody folks guys \
    friends sir madam both";

/// Words windows show as labels, placeholders and chat chrome. Capitalized,
/// each looks like a name.
const CHROME: &str = "\
    home search settings preferences file files edit view help window tools reply forward \
    send sent message messages inbox draft drafts subject compose new chat chats call \
    video online offline active away busy status note notes error warning info update \
    updates done cancel save delete archive share more menu open close back next channel \
    channels thread threads general unread mentions starred spam trash profile account \
    notifications members details pinned attach emoji add invite join leave mute edited \
    typing seen delivered read today yesterday now date time name email phone meeting \
    summary description title preview dashboard overview project projects untitled \
    document bot admin support system unknown user guest group direct private public \
    welcome loading contact contacts calendar favorites recent people copy dismiss options \
    format";

const CALENDAR: &str = "\
    monday tuesday wednesday thursday friday saturday sunday january february march april \
    may june july august september october november december mon tue tues wed thu thur \
    thurs fri sat sun jan feb mar apr jun jul aug sep sept oct nov dec";

/// Whether `word`, in any capitals, is in one of `lists`, each a list of
/// lowercase words.
fn is_listed(word: &str, lists: &[&str]) -> bool {
    let word = word.to_lowercase();
    lists
        .iter()
        .any(|list| list.split_whitespace().any(|listed| listed == word))
}

fn is_not_person(word: &str) -> bool {
    is_listed(word, &[NOT_PEOPLE, CHROME, CALENDAR])
        || NOT_NAMES.iter().any(|name| word.eq_ignore_ascii_case(name))
}

/// A word spelled like a name: a first capital, then lowercase letters.
fn is_name(word: &str) -> bool {
    let mut letters = word.chars();
    letters.next().is_some_and(char::is_uppercase)
        && word.chars().count() >= 2
        && letters.all(char::is_lowercase)
        && !is_not_person(word)
}

/// The names `text` opens with, up to three one space apart ("Priyanka
/// Sharma"), and the text after them.
fn leading_names(text: &str) -> (Vec<&str>, &str) {
    let mut names = Vec::new();
    let mut rest = text;
    while names.len() < 3 {
        let end = rest
            .find(|c: char| !c.is_alphabetic())
            .unwrap_or(rest.len());
        if !is_name(&rest[..end]) {
            break;
        }
        names.push(&rest[..end]);
        rest = &rest[end..];
        match rest.strip_prefix(' ') {
            Some(after)
                if is_name(
                    after
                        .split(|c: char| !c.is_alphabetic())
                        .next()
                        .unwrap_or(""),
                ) =>
            {
                rest = after;
            }
            _ => break,
        }
    }
    (names, rest)
}

/// The names `text` ends with, up to three.
fn trailing_names(text: &str) -> Vec<&str> {
    let mut names: Vec<&str> = text
        .split_whitespace()
        .rev()
        .take_while(|word| is_name(word))
        .take(3)
        .collect();
    names.reverse();
    names
}

fn starts_with_time(text: &str) -> bool {
    TIME.is_match(text.trim_start_matches(|c: char| c.is_whitespace() || ",-–—·|•([".contains(c)))
}

static TIME_PREFIX: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"^[\[(]?\d{1,2}:\d{2}(?::\d{2})?\s*(?:[AaPp]\.?[Mm]\.?)?[\])]?\s*[-–—|·]?\s*")
});
static TIME: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)^(?:\d{1,2}:\d{2}|\d{1,2}\s?[ap]\.?m\b|today\b|yesterday\b|now\b|just now\b|\d+\s?(?:m|min|mins|h|hr|hrs|d)\b|(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\b)",
    )
});
static STATUS: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"(?i)^(?:active|online|offline|away|busy|last seen|typing|in a meeting)\b")
});
static SIGN_OFF: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)^(?:thanks|thank you|thx|cheers|best|best regards|kind regards|warm regards|regards|sincerely|love|talk soon|--)\s*[,.!]?$",
    )
});
static ADDRESS_LIST: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"(?i)^(?:from|to|cc|bcc|reply-to|with|attendees|participants|organizer)\s*:\s*(.+)$")
});
static PRODUCT: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"\b(\p{Lu}\p{Ll}+)\s+(?:integration|plugin|workspace|dashboard|API)\b")
});
static ADDRESSEE: LazyLock<Regex> =
    LazyLock::new(|| regex(r"(?i)\b(?:ask|tell|ping|thank|email|contact|invite)\s+"));
static GREETING: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)^(?:hi|hey|hello|hiya|yo|dear|thanks|thank you|thx|cheers|congrats|sorry|morning|good morning)\b[\s,]*",
    )
});
static WROTE: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"\s(?:wrote|replied|commented|reacted|mentioned you|is typing|are typing)\b")
});
static EMAIL: LazyLock<Regex> = LazyLock::new(|| regex(r#"<[^>]*>|\S+@\S+|["']"#));

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("a fixed pattern compiles")
}

/// Code names and file names on one line: a file name anywhere
/// ("screen.rs", "README.md"), a name joined by underscores anywhere
/// ("user_id", "MAX_RETRIES"), and a name joined by capitals ("getUser",
/// "RecognitionTerm") on a line that reads as code.
fn code_terms(line: &str) -> Vec<&str> {
    let code = is_code(line);
    let mut terms = Vec::new();
    for token in line.split(|c: char| c.is_whitespace() || "()[]{}<>,;\"'`=|!?*&+".contains(c)) {
        if token.contains('@') || token.contains("://") {
            continue;
        }
        for piece in token.split(':') {
            let piece = piece.trim_matches(|c: char| !c.is_alphanumeric() && c != '_');
            let file = piece.rsplit(['/', '\\']).next().unwrap_or("");
            if is_file_name(file) {
                terms.push(file);
                continue;
            }
            terms.extend(
                piece
                    .split(|c: char| !c.is_alphanumeric() && c != '_')
                    .filter(|name| is_code_name(name, code)),
            );
        }
    }
    terms
}

fn is_code(line: &str) -> bool {
    let line = line.trim();
    const HOLDS: [&str; 12] = [
        "();", "){", ") {", "=>", "->", "::", " = ", "&&", "||", "!=", "==", "`",
    ];
    const KEYWORDS: &str = "import from use fn pub def class const let var function return struct";
    ["//", "#include", "if ("]
        .iter()
        .any(|open| line.starts_with(open))
        || line
            .split_once(' ')
            .is_some_and(|(first, _)| is_listed(first, &[KEYWORDS]))
        || HOLDS.iter().any(|hold| line.contains(hold))
        || line.ends_with([';', '{'])
}

fn is_file_name(name: &str) -> bool {
    const EXTENSIONS: [&str; 46] = [
        "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rb", "go", "java", "kt", "kts",
        "swift", "m", "mm", "c", "h", "cc", "cpp", "hpp", "cs", "php", "sh", "ps1", "md", "mdx",
        "txt", "json", "yaml", "yml", "toml", "xml", "html", "css", "scss", "sql", "proto", "lock",
        "gradle", "plist", "csv", "vue", "svelte", "dart", "lua",
    ];
    let Some((stem, extension)) = name.rsplit_once('.') else {
        return false;
    };
    (MINIMUM_TERM_LENGTH..=LONGEST_TERM).contains(&name.chars().count())
        && EXTENSIONS.contains(&extension.to_lowercase().as_str())
        && stem.chars().any(char::is_alphabetic)
        && stem
            .chars()
            .all(|c| c.is_alphanumeric() || "_-.".contains(c))
}

/// Whether `name` is a name only code uses. Its digits are few, so a hash or
/// a key is not one.
fn is_code_name(name: &str, code: bool) -> bool {
    let length = name.chars().count();
    let letters = name.chars().filter(|c| c.is_alphabetic()).count();
    if !(MINIMUM_TERM_LENGTH..=LONGEST_TERM).contains(&length)
        || letters < MINIMUM_TERM_LENGTH
        || length - letters - name.matches('_').count() > 2
        || !name.starts_with(|c: char| c.is_alphabetic() || c == '_')
        || NOT_NAMES.iter().any(|bad| name.eq_ignore_ascii_case(bad))
    {
        return false;
    }
    if name.trim_matches('_').contains('_') {
        return true;
    }
    let inner_capital = name.chars().skip(1).any(char::is_uppercase);
    let lowercase = name.chars().any(char::is_lowercase);
    code && inner_capital && lowercase && capital_parts(name).count() > 1
}

/// Lowercase words alone, so spacing and punctuation cannot tell the draft
/// from the window's copy of it.
fn plain(text: &str) -> String {
    text.split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(str::to_lowercase)
        .collect::<Vec<_>>()
        .join(" ")
}

/// Whether a line is chrome, not conversation: a time, a placeholder, or a
/// row of labels.
fn is_noise(line: &str) -> bool {
    let words: Vec<String> = line
        .split(|c: char| !c.is_alphanumeric() && c != ':')
        .filter(|word| !word.is_empty())
        .map(str::to_lowercase)
        .collect();
    if !line.chars().any(char::is_alphabetic) {
        return true;
    }
    if words.len() <= 5 && words.iter().all(|word| is_time_word(word)) {
        return true;
    }
    if PLACEHOLDER.is_match(line) {
        return true;
    }
    words.len() <= 4
        && !line.contains(['.', '!', '?'])
        && words.iter().all(|word| {
            is_listed(word, &[CHROME, "mark as like react"])
                || NOT_NAMES.iter().any(|name| word.eq_ignore_ascii_case(name))
        })
}

fn is_time_word(word: &str) -> bool {
    is_listed(
        word,
        &[
            CALENDAR,
            "am pm at ago just now today yesterday edited seen delivered read sent min mins",
        ],
    ) || word.chars().all(|c| c.is_ascii_digit() || c == ':')
        || TIME.is_match(word)
}

static PLACEHOLDER: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)^(?:type a (?:message|reply)|write a (?:message|reply|comment)|send a message|add a comment|leave a comment|reply in thread|reply to .{1,40}|start a new message|enter a message|type here|say something|search(?: .{1,40})?|message [#@]?[^.!?]{1,40})[.…]*$",
    )
});

fn shorten(line: &str) -> String {
    match line.char_indices().nth(LONGEST_LINE) {
        Some((at, _)) => format!("{}…", &line[..at]),
        None => line.to_string(),
    }
}

/// The cursor can fall in the middle of a secret or URL. Check the joined
/// field before splitting it into a document and spelling hints.
pub fn private_field(before: &str, after: &str) -> bool {
    private_context(before, "", after)
}

/// Checks the full focused field including any selected text for addresses,
/// numeric codes, secret query strings, keys, cards or tokens.
pub fn private_context(before: &str, selected: &str, after: &str) -> bool {
    let field = format!("{before}{selected}{after}");
    let field = field.trim();
    let address = !field.contains(char::is_whitespace)
        && (field.starts_with("https://")
            || field.starts_with("http://")
            || field.starts_with("www."));
    address
        || (field.chars().any(char::is_numeric) && !field.chars().any(char::is_alphabetic))
        || SECRET_QUERY.is_match(field)
        || redact_sensitive(field) != field
        || (!selected.is_empty() && holds_secret(selected))
}

/// A placeholder or a URL with a query should stay out of the model's
/// cursor document without losing the rest of the conversation.
pub fn omit_cursor(before: &str, after: &str) -> bool {
    let field = format!("{before}{after}");
    PLACEHOLDER.is_match(field.trim())
        || LINK
            .find_iter(&field)
            .any(|link| link.as_str().contains(['?', '#']))
}

/// `text` with passwords, keys, tokens, one-time codes and card numbers
/// hidden, and the query of each link left out. For text a model reads as
/// background.
pub fn hide_secrets(text: &str) -> String {
    redact(text)
}

/// Whether `text` holds a password, key, token, one-time code or card
/// number. Text that must reach a model exactly, such as text it is asked
/// to change, cannot have them hidden, so it stays on the device instead.
pub fn holds_secret(text: &str) -> bool {
    SECRET_QUERY.is_match(text) || redact_sensitive(text) != text
}

/// `line` with passwords, keys, tokens, one-time codes and card numbers
/// hidden, and the query of each link left out.
fn redact(line: &str) -> String {
    let line = LINK.replace_all(line, |link: &Captures| {
        if SECRET_QUERY.is_match(&link[0]) {
            "[link]".to_string()
        } else {
            link[1].to_string()
        }
    });
    redact_sensitive(&line)
}

fn redact_sensitive(line: &str) -> String {
    const HIDDEN: &str = "[redacted]";
    let line = LABELED_SECRET.replace_all(line, |found: &Captures| {
        format!("{}{}{HIDDEN}", &found[1], &found[2])
    });
    let line = KNOWN_KEY.replace_all(&line, HIDDEN);
    let line = CARD.replace_all(&line, HIDDEN);
    let line =
        ONE_TIME_CODE.replace_all(&line, |found: &Captures| format!("{}{HIDDEN}", &found[1]));
    let line = LONG_TOKEN.replace_all(&line, |found: &Captures| {
        let token = &found[0];
        // Random: digits among letters of both cases, or hexadecimal.
        let random = token.chars().any(|c| c.is_ascii_digit())
            && ((token.chars().any(char::is_uppercase) && token.chars().any(char::is_lowercase))
                || token.chars().all(|c| c.is_ascii_hexdigit() || c == '-'));
        if random {
            HIDDEN.to_string()
        } else {
            token.to_string()
        }
    });
    line.into_owned()
}

static LINK: LazyLock<Regex> = LazyLock::new(|| regex(r"(https?://[^\s?#]+)[^\s]*"));
static SECRET_QUERY: LazyLock<Regex> = LazyLock::new(|| {
    regex(r"(?i)[?&#](?:[a-z_]*token|key|api_key|sig|signature|secret|password|code|auth)=")
});
static LABELED_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"(?i)\b(pass(?:word|code|wd)?|pwd|pin|otp|secret|token|api[ _-]?key|access[ _-]?key|private[ _-]?key|client[ _-]?secret)(\s*[:=]\s*|\s+(?:is|was)\s*:?\s*)\S+",
    )
});
static KNOWN_KEY: LazyLock<Regex> = LazyLock::new(|| {
    regex(
        r"\b(?:(?:sk|pk|rk)[-_][A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]*)",
    )
});
static CARD: LazyLock<Regex> = LazyLock::new(|| regex(r"\b(?:\d[ -]?){12,18}\d\b"));
static ONE_TIME_CODE: LazyLock<Regex> =
    LazyLock::new(|| regex(r"(?i)(\b(?:code|otp|verification|passcode)\b[^\d\n]{0,20})\d{4,8}\b"));
static LONG_TOKEN: LazyLock<Regex> = LazyLock::new(|| regex(r"[A-Za-z0-9+/_=-]{32,}"));

#[cfg(test)]
mod tests {
    use super::*;

    fn shown(text: &str) -> Vec<String> {
        screen_terms(text, &[])
            .into_iter()
            .map(|term| term.text)
            .collect()
    }

    #[test]
    fn names_brands_and_acronyms_are_terms() {
        assert_eq!(
            shown("Hi Priyanka, is Kubernetes ready for the Xiaomi and NVIDIA demo on Qwen3?"),
            ["Priyanka", "Kubernetes", "Xiaomi", "NVIDIA", "Qwen3"]
        );
    }

    #[test]
    fn ordinary_words_are_not_terms() {
        // Labels, sentence starts and shouted words are common words.
        assert!(shown("File Edit View Settings. Please reply TODAY, thanks").is_empty());
        // Sizes, numbers, hashes and plain lowercase words name nothing.
        assert!(shown("100ms 1080p 2024 A3F9C2 kubernetes x86").is_empty());
        // Too long in capitals to be an acronym.
        assert!(shown("KUBERNETES").is_empty());
        // A common word in odd capitals is still a common word.
        assert!(shown("so yOU and wE said THEY tHe ABOUT aBoUt it").is_empty());
    }

    #[test]
    fn buttons_and_code_tags_are_not_terms() {
        assert!(shown("Mark it done or Snooze, then Retry").is_empty());
        assert!(shown("TODO fix\n// TODO: retry\n# FIXME: and the docs\nToggle").is_empty());
        assert!(shown("then RETRY or todo or ToDo").is_empty());
        // Other words in capitals before a colon are still acronyms.
        assert_eq!(shown("AWS:\nNVIDIA:"), ["AWS", "NVIDIA"]);
        assert_eq!(shown("// TODO: move the AWS keys"), ["AWS"]);
    }

    #[test]
    fn a_first_capital_names_something_only_inside_a_sentence() {
        // Labels and the start of a sentence are capitalized too.
        assert!(shown("Toggle Sidebar\nSnooze\nOnboarding").is_empty());
        assert!(shown("Refactoring is done. Onboarding: starts now").is_empty());
        assert_eq!(shown("then ask Priyanka about it"), ["Priyanka"]);
        // A brand or an acronym is marked wherever it stands.
        assert_eq!(shown("ChatGPT\nNVIDIA"), ["ChatGPT", "NVIDIA"]);
    }

    #[test]
    fn compound_brands_survive_headings_and_sentences() {
        let text =
            "TalkMate\nGitHub\nFluidVoice\nServeMate\ntry OpenAI with ChatGPT, FastMail and OneDrive";
        let brands = [
            "TalkMate",
            "GitHub",
            "FluidVoice",
            "ServeMate",
            "OpenAI",
            "ChatGPT",
            "FastMail",
            "OneDrive",
        ];
        assert_eq!(shown(text), brands);
        assert_eq!(context("", text), brands);
        assert_eq!(context("TalkMate", ""), ["TalkMate"]);
    }

    #[test]
    fn code_identifiers_ui_labels_and_odd_casing_are_not_brands() {
        let words = "\
            isReady getUser setTimeout iPhone ToDo HEllo \
            ONboarding REfactoring DEbugging \
            HeLlo AbOut ToDay SomeThing PassWord UserName HomePage DataBase ScreenShot KeyBoard \
            UserProfile UserSettings AppSettings EditProfile NewMessage SendMessage \
            CloseWindow SaveDraft OpenSidebar ToggleSidebar MainWindow WindowText \
            TextMode PullRequest ErrorMessage DarkMode SignIn LogOut";
        assert!(shown(words).is_empty(), "{:?}", shown(words));
        assert!(context("", words).is_empty(), "{:?}", context("", words));
        // Code-only PascalCase types are flagged as code so vocabulary::apply
        // never joins ordinary speech into them.
        let code_only = context_terms("", "pub struct FastPath {\nstruct UserProfile {", &[]);
        assert_eq!(
            code_only
                .iter()
                .map(|term| (term.text.as_str(), term.code))
                .collect::<Vec<_>>(),
            [("FastPath", true), ("UserProfile", true)]
        );
        // One uncommon part makes a camelCase name.
        assert_eq!(shown("getKubernetesPod"), ["getKubernetesPod"]);
        assert_eq!(
            capital_parts("getHTTPResponse2xx").collect::<Vec<_>>(),
            ["get", "HTTPResponse2xx"]
        );
    }

    #[test]
    fn the_most_shown_terms_come_first_and_only_so_many() {
        assert_eq!(
            shown("we saw Xiaomi ask Priyanka, then Priyanka's reply reached Priyanka and Okta"),
            ["Priyanka", "Xiaomi", "Okta"]
        );
        let page: String = ('a'..='z').map(|c| format!("and Zq{c}x Vw{c}k ")).collect();
        assert_eq!(shown(&page).len(), MAXIMUM_TERMS);
    }

    #[test]
    fn a_saved_term_keeps_its_saved_spelling() {
        let saved = [RecognitionTerm {
            aliases: vec!["Xiaomee".into()],
            ..RecognitionTerm::new("xiaomi")
        }];
        let terms = screen_terms("the Xiaomi and Xiaomee met Priyanka", &saved);
        assert_eq!(
            terms,
            [RecognitionTerm {
                shown: true,
                ..RecognitionTerm::new("Priyanka")
            }]
        );
    }

    fn context(near_cursor: &str, window: &str) -> Vec<String> {
        context_terms(near_cursor, window, &[])
            .into_iter()
            .map(|term| term.text)
            .collect()
    }

    const CHAT: &str = "Priyanka Sharma\n\
        Active now\n\
        Search\n\
        Priyanka Sharma  10:42 AM\n\
        can you check the deploy for the Xiaomi build?\n\
        Alex Rivera  10:44 AM\n\
        I pushed a fix in auth_service.rs\n\
        Mark as read\n\
        Sure, I'll ask Alex to look\n\
        Message Priyanka Sharma";

    #[test]
    fn screenshot_only_adds_missing_lines_that_fit() {
        let mut chat = "Hi Sarah".to_string();
        append_excerpt(&mut chat, "Hi Sarah\nAsk Priyanka");
        assert_eq!(chat, "Hi Sarah\nAsk Priyanka");
        append_excerpt(&mut chat, &"ß".repeat(EXCERPT_LENGTH));
        assert_eq!(chat, "Hi Sarah\nAsk Priyanka");
    }

    #[test]
    fn a_chat_names_its_people_first() {
        // Screen Vocabulary sees a brand; the people stand where names open
        // a line, which it leaves out.
        assert_eq!(shown(CHAT), ["Xiaomi"]);
        assert_eq!(
            context("Sure, I'll ask Alex to look", CHAT),
            [
                "Alex",
                "Priyanka",
                "Sharma",
                "Rivera",
                "auth_service.rs",
                "Xiaomi"
            ]
        );
    }

    #[test]
    fn a_common_word_names_a_person_only_with_evidence() {
        // A line with a name alone could be a label.
        assert!(context("", "Alex\nWeekly Sync\nWeekly Sync\nMark as read").is_empty());
        assert!(context("", "Update: shipped\nNote: soon").is_empty());
        // A second line, or one place only a person stands, is evidence.
        assert_eq!(context("", "Alex\nAlex: running late"), ["Alex"]);
        assert_eq!(context("", "Sarah: hi\nSarah: you there?"), ["Sarah"]);
        assert_eq!(context("Thanks Sarah!", ""), ["Sarah"]);
        assert_eq!(context("", "ping @Sarah about it"), ["Sarah"]);
        assert_eq!(context("", "Alex is typing"), ["Alex"]);
        assert_eq!(context("", "[09:15] Mark: on my way"), ["Mark"]);
        // A greeting to a group names no one.
        assert!(context("Hi All, Thank You", "Hey Team").is_empty());
        // Labels and placeholders stay out.
        assert!(context(
            "",
            "File Edit View Settings\nToggle Sidebar\nType a message"
        )
        .is_empty());
    }

    #[test]
    fn conversation_hints_exclude_sensitive_values_even_when_they_resemble_names() {
        let chat =
            "Priyanka Sharma\nCan you ask Alex about the Linear integration?\nPassword: HiddenWord";
        assert_eq!(context("", chat), ["Priyanka", "Sharma", "Alex", "Linear"]);
        assert!(!conversation_excerpt("", chat).contains("HiddenWord"));
        // Split-line labeled secrets must also be redacted from both terms and excerpts.
        let split_secret = "Priyanka Sharma\nPassword:\nExampleValue";
        assert!(!conversation_excerpt("", split_secret).contains("ExampleValue"));
        assert!(!context("", split_secret).contains(&"ExampleValue".to_string()));
        assert!(private_field("Password: Hid", "denWord"));
        assert!(private_field("123", "456"));
        assert!(private_field("https://example.", "com"));
        assert!(!private_field("Hey Priyanka,", " how's the build?"));
    }

    #[test]
    fn a_mail_names_its_sender_recipients_and_quoted_writer() {
        let mail = "From: Sarah Chen <sarah.chen@example.com>\n\
            To: Me <me@example.com>, Dev Team <dev@example.com>\n\
            Subject: Launch plan\n\
            On Tue, Dec 3, 2024 at 10:00 AM Mark Davis <mark@example.com> wrote:\n\
            > Looks good. Ask Okta about SSO.\n\
            Best,\n\
            Jordan";
        assert_eq!(
            context("Hi Sarah,\n", mail),
            ["Sarah", "Chen", "Mark", "Davis", "Jordan", "Okta", "SSO"]
        );
    }

    #[test]
    fn code_names_and_file_names_are_terms() {
        let editor = "src/vocabulary/screen.rs\n\
            pub fn context_terms(near_cursor: &str) -> Vec<RecognitionTerm> {\n\
            let limit = MAXIMUM_TERMS;\n\
            // TODO: retry the getUser call\n\
            See README.md and Kubernetes docs";
        assert_eq!(
            context("fix the bug in ", editor),
            [
                "screen.rs",
                "context_terms",
                "near_cursor",
                "RecognitionTerm",
                "MAXIMUM_TERMS",
                "getUser",
                "README.md",
                "Vec",
                "Kubernetes",
            ]
        );
        // Outside code, joined common words stay out; underscores and file
        // names do not.
        assert_eq!(
            context("", "isReady said the user_id in notes.txt"),
            ["user_id", "notes.txt"]
        );
        // Keys and hashes are not names.
        assert!(context("", concat!("let key = sk_", "live_9f8a7b6c5d4e3f2a1b0c;")).is_empty());
    }

    #[test]
    fn terms_near_the_cursor_come_before_the_window() {
        assert_eq!(
            context(
                "ask about Grafana",
                "Kubernetes, Kubernetes and Grafana docs"
            ),
            ["Grafana", "Kubernetes"]
        );
    }

    #[test]
    fn a_saved_term_wins_over_the_context() {
        let saved = [RecognitionTerm {
            aliases: vec!["Rivera".into()],
            ..RecognitionTerm::new("priyanka")
        }];
        let terms: Vec<String> = context_terms("", CHAT, &saved)
            .into_iter()
            .map(|term| term.text)
            .collect();
        assert_eq!(terms, ["Sharma", "Alex", "auth_service.rs", "Xiaomi"]);
    }

    #[test]
    fn the_excerpt_is_the_conversation_without_chrome_or_the_draft() {
        assert_eq!(
            conversation_excerpt("Sure, I'll ask Alex to look", CHAT),
            "Priyanka Sharma\n\
             Priyanka Sharma  10:42 AM\n\
             can you check the deploy for the Xiaomi build?\n\
             Alex Rivera  10:44 AM\n\
             I pushed a fix in auth_service.rs"
        );
        assert_eq!(
            conversation_excerpt("", "  \n10:42 AM\nToday\nSearch\n"),
            ""
        );
    }

    #[test]
    fn the_excerpt_hides_secrets() {
        let window = "Sam: my password is hunter2\n\
            Sam: the key is sk-proj-abcdefghijklmnop1234, token: abc.def\n\
            Bank: your verification code is 482913\n\
            Sam: card 4111 1111 1111 1111 exp soon\n\
            Sam: see https://example.com/reset?token=abc123 or https://example.com/docs?page=2\n\
            Sam: hash 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08\n\
            Sam: call me at 555 0100 about room 42";
        assert_eq!(
            conversation_excerpt("", window),
            "Sam: my password is [redacted]\n\
             Sam: the key is [redacted], token: [redacted]\n\
             Bank: your verification code is [redacted]\n\
             Sam: card [redacted] exp soon\n\
             Sam: see [link] or https://example.com/docs\n\
             Sam: hash [redacted]\n\
             Sam: call me at 555 0100 about room 42"
        );
    }

    #[test]
    fn the_excerpt_keeps_the_lines_nearest_the_draft_within_its_length() {
        let mut window: String = (0..200)
            .map(|at| format!("Sam: message number {at} about the launch\n"))
            .collect();
        window.push_str("my reply goes here\nSettings\nSam: a footer note after it\n");
        let excerpt = conversation_excerpt("my reply goes here", &window);
        assert!(excerpt.chars().count() <= EXCERPT_LENGTH);
        assert!(excerpt.ends_with("Sam: message number 199 about the launch"));
        assert!(!excerpt.contains("number 0 "));
        assert!(!excerpt.contains("footer"));
        // A short window keeps every line, the ones after the draft too.
        assert_eq!(
            conversation_excerpt("my reply", "Sam: hi\nmy reply\nSam: a footer note"),
            "Sam: hi\nSam: a footer note"
        );
        // A very long line is cut.
        let long = format!("Sam: {}", "word ".repeat(200));
        assert_eq!(
            conversation_excerpt("", &long).chars().count(),
            LONGEST_LINE + 1
        );
    }
}
