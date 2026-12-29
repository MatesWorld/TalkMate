//! Moves the models an earlier TalkMate downloaded to ServeMate's
//! folder, so nobody downloads them again.
//!
//! Before the server ran the models, the app kept them in `models` in its
//! data folder: each speech model in a folder of its own, the cleanup models
//! in `cleanup`. The server keeps every model side by side in its own
//! `models` folder, under the file names of its catalogue
//! (`server/src/catalogue.json`).
//!
//! [`move_models`] runs at every launch, before the server starts. It can be
//! stopped at any point and run again: a file is moved by renaming, or copied
//! under another name first when the folders are on different disks. Once
//! everything is moved, the old folder is gone and there is nothing to do.

use std::fs;
use std::io;
use std::path::Path;

/// A speech model as the app kept it: `folder/file` in its models folder.
struct SpeechFile {
    folder: &'static str,
    file: &'static str,
    bytes: u64,
}

/// The speech models that are one file. The server keeps each under the same
/// file name.
const SPEECH_FILES: [SpeechFile; 3] = [
    SpeechFile {
        folder: "fluid-speech-pro-gguf",
        file: "fluid-speech-pro-Q8_0.gguf",
        bytes: 741_819_456,
    },
    SpeechFile {
        folder: "qwen3-asr-1.7b",
        file: "Qwen3-ASR-1.7B-Q8_0.gguf",
        bytes: 2_185_030_624,
    },
    SpeechFile {
        folder: "rumble-2-flash-gguf",
        file: "rumble-2-flash-Q8_0.gguf",
        bytes: 557_328_064,
    },
];

/// The Fluid Speech models as a Mac runs them: a folder of compiled CoreML
/// models each, which the server keeps under the same name.
const COREML_FOLDERS: [&str; 1] = ["fluid-speech-pro-coreml"];
/// What a complete CoreML folder holds, as the server's catalogue lists it.
const COREML_MODELS: [&str; 4] = [
    "Preprocessor.mlmodelc",
    "Encoder.mlmodelc",
    "Decoder.mlmodelc",
    "JointDecisionv3.mlmodelc",
];

/// The cleanup models, in the app's `cleanup` folder, with their sizes. The
/// server keeps each under the same file name.
const CLEANUP_FOLDER: &str = "cleanup";
const CLEANUP_FILES: [(&str, u64); 2] = [
    ("s1-mini-q4_k_m.gguf", 484_219_808),
    ("Emberon-2-Q4_K_M.gguf", 199_996_928),
];
/// S1-ASR-Cleanup is no longer offered, so its file is removed.
const REMOVED_CLEANUP_FILES: [&str; 1] = ["s1-asr-cleanup-v1.0-Q4_K_M.gguf"];

/// Folders of models that earlier versions replaced, or that are no longer
/// offered (Fluid Speech Mini). The engine removed the replaced ones once a
/// newer model had loaded; a user who never got that far still has them.
const REPLACED_MODEL_FOLDERS: [&str; 11] = [
    "fluid-speech-mini-gguf",
    "fluid-speech-mini-coreml",
    "fluid-speech-mini-coreml.partial",
    "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8",
    "sherpa-onnx-nemo-parakeet-unified-en-0.6b-int8-non-streaming",
    "parakeet-unified-en-0.6b-gguf",
    "parakeet-ctc-110m-onnx",
    "parakeet-ctc-110m-onnx.installing",
    "parakeet-tdt-0.6b-v2",
    "parakeet-unified-en-0.6b",
    "parakeet-ctc-110m-coreml",
];

/// The app's note of which device ran a speech model faster, kept in the
/// model's folder. The server keeps the same words beside the model's file.
const DEVICE_CHOICE: &str = "provider-choice.txt";

/// Moves every model in `app_models`, the app's old models folder, to
/// `server_models`. Only complete models are moved; a download that never
/// finished is removed, and what TalkMate does not know stays where it is.
pub fn move_models(app_models: &Path, server_models: &Path) {
    move_known(app_models, server_models, &SPEECH_FILES, &CLEANUP_FILES);
}

/// [`move_models`] for the models in `speech_files` and `cleanup_files`.
fn move_known(
    app_models: &Path,
    server_models: &Path,
    speech_files: &[SpeechFile],
    cleanup_files: &[(&str, u64)],
) {
    if !app_models.is_dir() {
        return;
    }
    let started = std::time::Instant::now();
    if let Err(error) = fs::create_dir_all(server_models) {
        log::warn!("Models stay where they are: cannot create the server's folder: {error}");
        return;
    }
    // A Mac kept its speech models one folder down.
    for speech in [app_models.to_path_buf(), app_models.join("parakeet")] {
        for model in speech_files {
            let folder = speech.join(model.folder);
            let moved = move_file(
                &folder.join(model.file),
                &server_models.join(model.file),
                model.bytes,
            );
            let choice = folder.join(DEVICE_CHOICE);
            if moved {
                keep_device_choice(
                    &choice,
                    &server_models.join(format!("{}.device", model.file)),
                );
                remove_file(&choice);
            } else if !folder.join(model.file).exists() {
                remove_file(&choice);
            }
            remove_file(&folder.join(format!("{}.partial", model.file)));
            remove_empty(&folder);
        }
        for name in COREML_FOLDERS {
            move_folder(&speech.join(name), &server_models.join(name));
            remove_folder(&speech.join(format!("{name}.partial")));
        }
        for name in REPLACED_MODEL_FOLDERS {
            remove_folder(&speech.join(name));
        }
        remove_empty(&speech);
    }
    let cleanup = app_models.join(CLEANUP_FOLDER);
    for &(file, bytes) in cleanup_files {
        move_file(&cleanup.join(file), &server_models.join(file), bytes);
        remove_file(&cleanup.join(format!("{file}.partial")));
    }
    for file in REMOVED_CLEANUP_FILES {
        remove_file(&cleanup.join(file));
        remove_file(&cleanup.join(format!("{file}.partial")));
    }
    remove_empty(&cleanup);
    remove_empty(app_models);
    log::info!(
        "Moved the downloaded models to ServeMate's folder in {:?}",
        started.elapsed()
    );
}

/// Moves the model file at `from` to `to`, when it is complete: `bytes`
/// long. Says whether the model is at `to` afterwards.
fn move_file(from: &Path, to: &Path, bytes: u64) -> bool {
    let complete =
        |path: &Path| fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() == bytes);
    let Ok(found) = fs::metadata(from) else {
        return complete(to);
    };
    if !found.is_file() || found.len() != bytes {
        log::warn!("{} is not a complete model; left alone", from.display());
        return complete(to);
    }
    // The server already has it: an earlier run was stopped after its copy.
    if to.exists() {
        if !complete(to) {
            log::warn!("{} is incomplete; keeping the original", to.display());
            return false;
        }
        remove_file(from);
        return true;
    }
    // Another disk: the copy takes the model's name only once it is whole.
    let copy = to.with_extension("moving");
    let moved = fs::rename(from, to).or_else(|_| {
        fs::copy(from, &copy)?;
        if !complete(&copy) {
            return Err(io::Error::other("incomplete model copy"));
        }
        fs::rename(&copy, to)?;
        fs::remove_file(from)
    });
    match moved {
        Ok(()) => {
            // What a copy that was stopped left behind.
            remove_file(&copy);
            true
        }
        Err(error) => {
            log::warn!("{} could not be moved: {error}", from.display());
            complete(to)
        }
    }
}

/// Moves the CoreML folder at `from` to `to`, when it is complete.
fn move_folder(from: &Path, to: &Path) {
    if !COREML_MODELS.iter().all(|model| from.join(model).is_dir()) {
        return;
    }
    if to.is_dir() {
        if folder_copied(from, to).unwrap_or(false) {
            remove_folder(from);
        }
        return;
    }
    let moved = fs::rename(from, to).or_else(|_| {
        let copy = to.with_extension("moving");
        remove_folder(&copy);
        copy_folder(from, &copy)?;
        if !folder_copied(from, &copy)? {
            return Err(io::Error::other("incomplete model folder"));
        }
        fs::rename(&copy, to)?;
        fs::remove_dir_all(from)
    });
    if let Err(error) = moved {
        log::warn!("{} could not be moved: {error}", from.display());
    }
}

/// Even a folder with all four model names may lack a weights file.
fn folder_copied(from: &Path, to: &Path) -> io::Result<bool> {
    if !fs::symlink_metadata(to)?.is_dir() {
        return Ok(false);
    }
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        let source = entry.metadata()?;
        if source.is_dir() {
            if !folder_copied(&entry.path(), &target)? {
                return Ok(false);
            }
        } else {
            let copy = fs::symlink_metadata(target)?;
            if !copy.is_file() || copy.len() != source.len() {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

fn copy_folder(from: &Path, to: &Path) -> io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let target = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_folder(&entry.path(), &target)?;
        } else {
            fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

/// Carries a finished device choice (`cpu` or `gpu`) over to the server,
/// unless the server made its own. A test that never finished is not
/// carried: the server tests again.
fn keep_device_choice(from: &Path, to: &Path) {
    let Ok(choice) = fs::read_to_string(from) else {
        return;
    };
    let choice = choice.trim();
    if matches!(choice, "cpu" | "gpu") && !to.exists() {
        if let Err(error) = fs::write(to, choice) {
            log::warn!("{} could not be written: {error}", to.display());
        }
    }
}

fn remove_file(path: &Path) {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => {
            log::warn!("{} could not be removed: {error}", path.display());
        }
        _ => {}
    }
}

fn remove_folder(path: &Path) {
    match fs::remove_dir_all(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => {
            log::warn!("{} could not be removed: {error}", path.display());
        }
        _ => {}
    }
}

/// Removes `folder` when nothing is left in it. A folder that still holds
/// something TalkMate does not know stays.
fn remove_empty(folder: &Path) {
    let _ = fs::remove_dir(folder);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    /// A file `bytes` long, without writing them.
    fn file_of(path: &Path, bytes: u64) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::File::create(path).unwrap().set_len(bytes).unwrap();
    }

    /// The models under their own names, a millionth of their size.
    fn small_speech_files() -> Vec<SpeechFile> {
        let small = |model: &SpeechFile| SpeechFile {
            bytes: model.bytes / 1_000_000,
            ..*model
        };
        SPEECH_FILES.iter().map(small).collect()
    }

    fn small_cleanup_files() -> Vec<(&'static str, u64)> {
        let small = |(file, bytes): (&'static str, u64)| (file, bytes / 1_000_000);
        CLEANUP_FILES.into_iter().map(small).collect()
    }

    fn move_small(old: &Path, new: &Path) {
        move_known(old, new, &small_speech_files(), &small_cleanup_files());
    }

    fn folders() -> (tempfile::TempDir, PathBuf, PathBuf) {
        let data = tempfile::tempdir().unwrap();
        let old = data.path().join("models");
        let new = data.path().join("server").join("models");
        (data, old, new)
    }

    #[test]
    fn downloaded_models_move_to_the_server_and_the_old_folder_goes() {
        let (_data, old, new) = folders();
        // Windows and Linux: a speech model with its device choice, and the
        // cleanup models.
        let rumble = &small_speech_files()[2];
        file_of(&old.join(rumble.folder).join(rumble.file), rumble.bytes);
        fs::write(old.join(rumble.folder).join(DEVICE_CHOICE), "gpu").unwrap();
        let (emberon, emberon_bytes) = small_cleanup_files()[1];
        file_of(&old.join("cleanup").join(emberon), emberon_bytes);
        // S1-ASR-Cleanup is gone, as are models that were replaced.
        file_of(&old.join("cleanup").join(REMOVED_CLEANUP_FILES[0]), 10);
        file_of(&old.join("parakeet-ctc-110m-onnx").join("model.onnx"), 10);
        // A Mac: a CoreML folder and an audio LLM, one folder down.
        let coreml = old.join("parakeet").join("fluid-speech-pro-coreml");
        for model in COREML_MODELS {
            file_of(&coreml.join(model).join("weights").join("weight.bin"), 10);
        }
        // Fluid Speech Mini is no longer offered, so it is removed.
        let mini = old.join("parakeet").join("fluid-speech-mini-gguf");
        file_of(&mini.join("fluid-speech-mini-q4k.gguf"), 10);
        let mini_coreml = old.join("parakeet").join("fluid-speech-mini-coreml");
        for model in COREML_MODELS {
            file_of(&mini_coreml.join(model).join("model.mil"), 10);
        }

        move_small(&old, &new);

        assert_eq!(
            fs::metadata(new.join(rumble.file)).unwrap().len(),
            rumble.bytes
        );
        let choice = new.join(format!("{}.device", rumble.file));
        assert_eq!(fs::read_to_string(choice).unwrap(), "gpu");
        assert!(new.join(emberon).is_file());
        assert!(!new.join("fluid-speech-mini-q4k.gguf").exists());
        assert!(!new.join("fluid-speech-mini-coreml").exists());
        assert!(new
            .join("fluid-speech-pro-coreml/Encoder.mlmodelc/weights/weight.bin")
            .is_file());
        assert!(!new.join(REMOVED_CLEANUP_FILES[0]).exists());
        // Everything was TalkMate's, so nothing is left.
        assert!(!old.exists());
        // A second run has nothing to do.
        move_small(&old, &new);
        assert!(new.join(rumble.file).is_file());
    }

    #[test]
    fn only_complete_models_move_and_unknown_files_stay() {
        let (_data, old, new) = folders();
        let pro = &small_speech_files()[0];
        // A download that never finished, and a file cut short.
        file_of(
            &old.join(pro.folder).join(format!("{}.partial", pro.file)),
            100,
        );
        let (mini, mini_bytes) = small_cleanup_files()[0];
        file_of(&old.join("cleanup").join(mini), mini_bytes - 1);
        // A device test that never finished is not carried over.
        let qwen = &small_speech_files()[1];
        file_of(&old.join(qwen.folder).join(qwen.file), qwen.bytes);
        fs::write(old.join(qwen.folder).join(DEVICE_CHOICE), "testing 1").unwrap();
        // Half a CoreML folder, and a file of the user's own.
        let coreml = old.join("fluid-speech-pro-coreml");
        file_of(&coreml.join("Encoder.mlmodelc").join("model.mil"), 10);
        file_of(&old.join("my-notes.txt"), 10);

        move_small(&old, &new);

        assert!(new.join(qwen.file).is_file());
        assert!(!new.join(format!("{}.device", qwen.file)).exists());
        assert!(!new.join(pro.file).exists());
        assert!(!old.join(pro.folder).exists());
        assert!(!new.join(mini).exists() && old.join("cleanup").join(mini).is_file());
        assert!(!new.join("fluid-speech-pro-coreml").exists() && coreml.is_dir());
        assert!(old.join("my-notes.txt").is_file());
    }

    #[test]
    fn incomplete_destinations_never_replace_complete_originals() {
        let (_data, old, new) = folders();
        let pro = &small_speech_files()[0];
        let original = old.join(pro.folder).join(pro.file);
        file_of(&original, pro.bytes);
        file_of(&new.join(pro.file), pro.bytes - 1);
        let folder = COREML_FOLDERS[0];
        for model in COREML_MODELS {
            file_of(&old.join(folder).join(model).join("weights"), 10);
            file_of(&new.join(folder).join(model).join("weights"), 10);
        }
        let partial = new.join(folder).join(COREML_MODELS[0]).join("weights");
        file_of(&partial, 9);
        move_small(&old, &new);
        assert_eq!(fs::metadata(&original).unwrap().len(), pro.bytes);
        assert!(old.join(folder).is_dir());
        file_of(&partial, 10);
        move_small(&old, &new);
        assert!(!old.join(folder).exists());
    }

    #[test]
    fn a_move_that_was_stopped_is_finished_by_the_next_run() {
        let (_data, old, new) = folders();
        // Stopped after the copy took the model's name, before the old file
        // went: the server's copy is kept, with the choice the server made.
        let pro = &small_speech_files()[0];
        file_of(&old.join(pro.folder).join(pro.file), pro.bytes);
        fs::write(old.join(pro.folder).join(DEVICE_CHOICE), "gpu").unwrap();
        file_of(&new.join(pro.file), pro.bytes);
        fs::write(new.join(format!("{}.device", pro.file)), "cpu").unwrap();
        // Stopped during a copy: the half copy is no model.
        let (emberon, emberon_bytes) = small_cleanup_files()[1];
        file_of(&old.join("cleanup").join(emberon), emberon_bytes);
        file_of(&new.join(emberon).with_extension("moving"), 5);

        move_small(&old, &new);

        assert!(new.join(pro.file).is_file());
        let choice = new.join(format!("{}.device", pro.file));
        assert_eq!(fs::read_to_string(choice).unwrap(), "cpu");
        assert_eq!(
            fs::metadata(new.join(emberon)).unwrap().len(),
            emberon_bytes
        );
        assert!(!new.join(emberon).with_extension("moving").exists());
        assert!(!old.exists());
    }

    /// The server finds a moved model only under the name and size its
    /// catalogue gives it.
    #[test]
    fn every_model_moves_to_the_place_the_servers_catalogue_names() {
        let catalogue: serde_json::Value =
            serde_json::from_str(include_str!("../../server/src/catalogue.json")).unwrap();
        let models = catalogue["models"].as_array().unwrap();
        let listed: Vec<(&str, u64)> = models
            .iter()
            .map(|model| {
                (
                    model["file"].as_str().unwrap(),
                    model["bytes"].as_u64().unwrap(),
                )
            })
            .collect();
        // Models added since the move were never in the old folder, so only
        // the moved ones must be listed.
        let moved = SPEECH_FILES
            .iter()
            .map(|model| (model.file, model.bytes))
            .chain(CLEANUP_FILES);
        for file in moved {
            assert!(listed.contains(&file), "{file:?} is not in the catalogue");
        }
        let folders: Vec<&str> = models
            .iter()
            .filter_map(|model| model["coreml"]["folder"].as_str())
            .collect();
        for name in COREML_FOLDERS {
            assert!(folders.contains(&name), "{name} is not in the catalogue");
        }
    }
}
