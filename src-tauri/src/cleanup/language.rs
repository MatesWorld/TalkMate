//! Whether a transcript is English, the one language AI Text Cleanup's model
//! was trained on. Cleaning another language would mangle or translate it.

use whatlang::{Detector, Lang, Script};

use crate::asr::DictationLanguage;

/// Whether `text`, from a user who dictates in `languages` (empty: any), is
/// English. When unsure it is: a missed skip cleans as before, while a wrong
/// one leaves English uncleaned. whatlang alone misreads short dictations, so
/// Latin-script text is another language only when it has three or more
/// words of two letters or more, none of them common English, whatlang ranks
/// another of the user's languages first, and that is borne out by accented
/// letters outside names or by whatlang's confidence across all languages
/// (its confidence among just two is inflated).
pub fn is_english(text: &str, languages: &[DictationLanguage]) -> bool {
    use DictationLanguage::En;
    if languages == [En] {
        return true;
    }
    if !languages.is_empty() && !languages.contains(&En) {
        return false;
    }
    // Cyrillic, Devanagari, CJK and the like are never English.
    if whatlang::detect_script(text).is_some_and(|script| script != Script::Latin) {
        return false;
    }
    let words: Vec<&str> = text
        .split(|c: char| !c.is_alphanumeric() && c != '\'' && c != '’')
        // Spelled-out letters ("A P I") say nothing about the language.
        .filter(|word| word.chars().count() > 1)
        .collect();
    if words.len() < 3
        || words
            .iter()
            .any(|word| ENGLISH_WORDS.contains(&word.to_lowercase().replace('’', "'").as_str()))
    {
        return true;
    }
    let all: Vec<Lang> = DictationLanguage::all().filter_map(text_language).collect();
    let spoken: Vec<Lang> = languages
        .iter()
        .copied()
        .filter_map(text_language)
        .collect();
    let ranked = if spoken.is_empty() {
        Detector::with_allowlist(all.clone()).detect_lang(text)
    } else if spoken.iter().all(|&lang| lang == Lang::Eng) {
        return true;
    } else {
        Detector::with_allowlist(spoken).detect_lang(text)
    };
    if ranked.is_none_or(|lang| lang == Lang::Eng) {
        return true;
    }
    let confidence = Detector::with_allowlist(all)
        .detect(text)
        .map_or(0.0, |info| info.confidence());
    // Names such as "José" are capitalized and say nothing.
    let accented = words
        .iter()
        .any(|word| word.starts_with(char::is_lowercase) && word.chars().any(|c| !c.is_ascii()));
    let borne_out = accented || confidence >= 0.5 || (words.len() >= 6 && confidence >= 0.2);
    !borne_out
}

/// Common English words that are not words in the other languages, so a
/// dictation in those holds none. Left out are words they share, such as "a",
/// "i", "in", "is", "to", "do", "was", "will", "for", "my", "also" (German),
/// "of" and "over" (Dutch), "he" (Spanish), "are" (Romanian), "but" (French),
/// "all" and "just" (Swedish), "can" (Turkish), "see" (German), "be"
/// (Hungarian), "send" (Danish), "it" (Latvian), "one" (Croatian), "need"
/// (Estonian) and loanwords like "okay".
const ENGLISH_WORDS: &[&str] = &[
    "the", "and", "you", "your", "it's", "that", "this", "with", "were", "have", "has", "been",
    "i'm", "i'll", "i've", "i'd", "we're", "our", "they", "them", "their", "she", "his", "him",
    "what", "when", "where", "why", "how", "which", "who", "could", "would", "should", "not",
    "don't", "can't", "won't", "let's", "there", "here", "from", "about", "if", "or", "some",
    "any", "get", "got", "going", "know", "think", "want", "please", "thanks", "thank", "yes",
    "yeah", "now", "then", "than", "really", "very", "like", "more", "out", "up", "these", "those",
    "into", "after", "before", "because", "make", "call", "back",
];

/// whatlang's name for a language. Cantonese reads as Mandarin and Malay as
/// Indonesian; whatlang has no Maltese.
fn text_language(language: DictationLanguage) -> Option<Lang> {
    use DictationLanguage as D;
    Some(match language {
        D::En => Lang::Eng,
        D::Zh | D::Yue => Lang::Cmn,
        D::Ar => Lang::Ara,
        D::De => Lang::Deu,
        D::Fr => Lang::Fra,
        D::Es => Lang::Spa,
        D::Pt => Lang::Por,
        D::Id | D::Ms => Lang::Ind,
        D::It => Lang::Ita,
        D::Ko => Lang::Kor,
        D::Ru => Lang::Rus,
        D::Th => Lang::Tha,
        D::Vi => Lang::Vie,
        D::Ja => Lang::Jpn,
        D::Tr => Lang::Tur,
        D::Hi => Lang::Hin,
        D::Nl => Lang::Nld,
        D::Sv => Lang::Swe,
        D::Da => Lang::Dan,
        D::Fi => Lang::Fin,
        D::Pl => Lang::Pol,
        D::Cs => Lang::Ces,
        D::Fil => Lang::Tgl,
        D::Fa => Lang::Pes,
        D::El => Lang::Ell,
        D::Ro => Lang::Ron,
        D::Hu => Lang::Hun,
        D::Mk => Lang::Mkd,
        D::Bg => Lang::Bul,
        D::Hr => Lang::Hrv,
        D::Et => Lang::Est,
        D::Lv => Lang::Lav,
        D::Lt => Lang::Lit,
        D::Sk => Lang::Slk,
        D::Sl => Lang::Slv,
        D::Uk => Lang::Ukr,
        D::Mt => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use DictationLanguage::*;

    const SPOKEN: [&[DictationLanguage]; 4] = [&[En, De], &[En, Fr, Es], &[En, Nl], &[]];

    #[test]
    fn english_is_cleaned_however_short_or_terse() {
        for text in [
            "Sounds good",
            "LGTM, ship it",
            "Can you send me the deck before the meeting tomorrow?",
            "um so I think we should uh move the standup to ten",
            "Let's grab lunch at Café Müller on Friday",
            "Milk eggs bread butter",
            "Rollback deployment, Kubernetes pods crashlooping",
            "Happy birthday Sarah",
            "I agree completely",
            "Good morning team",
            "um I I use A P I.",
            "Ship v2 today",
            "José is running late",
            "Zürich meeting moved",
            "Schedule demo next week",
            "Password reset email resent",
        ] {
            for languages in SPOKEN {
                assert!(is_english(text, languages), "{text:?} as {languages:?}");
            }
        }
    }

    #[test]
    fn clear_other_languages_are_skipped() {
        for (text, languages) in [
            (
                "Ich bin morgen im Büro, lass uns dann sprechen.",
                &[En, De][..],
            ),
            (
                "Kannst du mir die Präsentation vor dem Termin schicken?",
                &[En, De],
            ),
            ("Je vais être en retard ce matin", &[En, Fr, Es]),
            ("Also ich komme morgen etwas später ins Büro", &[En, De]),
            ("Ik weet niet of hij morgen komt", &[En, Nl]),
            ("Le but de la réunion est de décider du budget", &[]),
            ("Voy a llegar tarde a la reunión", &[En, Fr, Es]),
            ("Dzięki, do zobaczenia jutro", &[]),
            ("Jag kommer att vara sen idag", &[]),
            ("मैं कल ऑफिस आऊँगा", &[En, Hi]),
            ("Я буду поздно", &[]),
        ] {
            assert!(!is_english(text, languages), "{text:?} as {languages:?}");
        }
    }

    #[test]
    fn the_languages_alone_decide_without_english_or_others() {
        assert!(is_english("Ich bin morgen im Büro", &[En]));
        assert!(!is_english("See you tomorrow", &[De]));
    }
}
