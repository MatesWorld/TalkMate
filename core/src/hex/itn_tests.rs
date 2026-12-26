//! Number cases from the reference's ITN tests (`tests/test_itn.py`).

use super::*;

fn words(spoken: &str) -> Vec<&str> {
    spoken.split_whitespace().collect()
}

#[test]
fn numbers_are_written_as_digits() {
    for (spoken, written) in [
        ("eight eight four one", "8841"),
        ("four oh one seven", "4017"),
        ("twenty four hundred", "2400"),
        ("two hundred fifty", "250"),
        ("one thousand two hundred", "1200"),
        ("forty two", "42"),
        ("three point five", "3.5"),
        ("zero point zero five", "0.05"),
        ("twenty four hundred dollars", "$2,400"),
        ("five hundred dollars", "$500"),
        ("forty two dollars and fifty cents", "$42.50"),
        ("twenty euros", "\u{20ac}20"),
        ("eighty pounds", "\u{a3}80"),
        ("twenty percent", "20%"),
        ("three point five percent", "3.5%"),
        ("seven thirty", "7:30"),
        ("seven thirty pm", "7:30 pm"),
        ("seven oh five am", "7:05 am"),
        ("nine o'clock", "9:00"),
        ("twenty first", "21st"),
        ("ninth", "9th"),
        ("fifty k", "50k"),
        ("twelve oh eight", "1208"),
        ("twenty oh four", "2004"),
        ("twelve oh eight pm", "12:08 pm"),
        ("one million two hundred thousand", "1200000"),
        ("three billion dollars", "$3,000,000,000"),
    ] {
        assert_eq!(number(&words(spoken)).as_deref(), Some(written), "{spoken}");
    }
}

#[test]
fn a_number_it_does_not_recognise_stays_as_heard() {
    for spoken in [
        "hello world",
        "foo dollars",
        "two two hundred",
        "hundred hundred",
    ] {
        assert_eq!(number(&words(spoken)), None, "{spoken}");
    }
    // Past u128 there is no amount to write.
    let huge = "9".repeat(45);
    assert_eq!(number(&[huge.as_str(), "dollars"]), None);
}

#[test]
fn the_punctuation_around_a_span_stays_with_it() {
    assert_eq!(
        format_with_punctuation(Kind::Number, &words("(two hundred fifty dollars),")).as_deref(),
        Some("($250),")
    );
    assert_eq!(
        format_with_punctuation(Kind::Number, &words("hello,")),
        None
    );
}

#[test]
fn explicit_minutes_allow_twenty_four_hour_times() {
    for (words, expected) in [
        (vec!["twenty", "thirty", "hours"], "20:30"),
        (vec!["twenty", "three", "thirty"], "23:30"),
        (vec!["23", "59"], "23:59"),
        (vec!["zero", "30"], "0:30"),
        (vec!["18", "05"], "18:05"),
        (vec!["18", "00"], "18:00"),
    ] {
        assert_eq!(number(&words).as_deref(), Some(expected));
    }
    assert_eq!(number(&["twenty", "one"]).as_deref(), Some("21"));
    assert_eq!(number(&["twenty", "thirty", "pm"]), None);
}

#[test]
fn spoken_years_are_not_clocks_without_anchors() {
    for words in [
        vec!["twenty", "twenty", "six"],
        vec!["nineteen", "forty", "five"],
        vec!["twenty", "twenty"],
    ] {
        assert!(!number(&words).is_some_and(|text| text.contains(':')));
    }
    assert_eq!(
        number(&["seven", "thirty", "a.m."]).as_deref(),
        Some("7:30 am")
    );
    assert_eq!(
        number(&["seven", "thirty", "p.m."]).as_deref(),
        Some("7:30 pm")
    );
}
