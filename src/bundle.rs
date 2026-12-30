use crate::macho;
use crate::orientation::Orientations;
use crate::registry::{Instance, private_dir};
use crate::storage;
use appsim::wire::{Error, Result};
use plist::Value as Plist;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read, Seek};
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path};

const INVALID: Error = Error("invalid_build");
const AGENT: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/agent.dylib"));
const LAUNCHER: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/launcher"));

pub struct Inspection {
    pub build: String,
    pub bundle: String,
    pub executable: String,
    minimum: u32,
    images: usize,
    orientations: Orientations,
    scene_schemes: Vec<String>,
}

impl Inspection {
    pub fn check_initial_url(&self, url: &str) -> Result<()> {
        let expected = appsim::wire::custom_scheme(url)?;
        if !self
            .scene_schemes
            .iter()
            .any(|s| s.eq_ignore_ascii_case(expected))
        {
            return Err(Error("unsupported"));
        }
        Ok(())
    }

    pub fn describe(&self) -> Value {
        json!({
            "build":self.build,"bundle":self.bundle,"executable":self.executable,
            "orientations":self.orientations.supported(),
            "supports_initial_url": !self.scene_schemes.is_empty(),
            "platform":"ios-simulator","architecture":"arm64","images":self.images,
            "minimum_os":format!("{}.{}.{}",self.minimum>>16,(self.minimum>>8)&255,self.minimum&255),
            "signer":"/usr/bin/codesign","runtime":"catalyst","compatibility":"unverified",
            "excluded":["PlugIns","Extensions","AppClips","Watch"]
        })
    }
}

fn property_list(path: &Path) -> Result<plist::Dictionary> {
    let file = storage::regular(&path.join("Info.plist"))?;
    if file.metadata()?.len() > 8 * 1024 * 1024 {
        return Err(INVALID);
    }
    Plist::from_reader(file)
        .map_err(|_| INVALID)?
        .into_dictionary()
        .ok_or(INVALID)
}

// Foundation names its atomic-replacement directory after CFBundleName,
// which may differ from the binary. Pass one validated component to the
// launcher and retain the executable fallback for unnamed bundles.
pub fn replacement_name(prepared: &Path) -> Result<Option<String>> {
    let info = property_list(prepared)?;
    Ok(info
        .get("CFBundleName")
        .and_then(Plist::as_string)
        .filter(|s| valid_replacement_name(s))
        .map(str::to_owned))
}

fn valid_replacement_name(name: &str) -> bool {
    !matches!(name, "" | "." | "..")
        && name.len() <= 200
        && !name.contains(['/', ':'])
        && !name.chars().any(char::is_control)
}

#[test]
fn replacement_directory_prefix_is_one_bounded_component() {
    for name in ["Sample", "Two words", "Aplicação"] {
        assert!(valid_replacement_name(name));
    }
    for name in [
        "",
        ".",
        "..",
        "relative/file",
        "a:b",
        "bad\0name",
        "bad\nname",
        &"x".repeat(201),
    ] {
        assert!(!valid_replacement_name(name));
    }
}

pub fn inspect(path: &Path, profile: appsim::PhoneProfile) -> Result<Inspection> {
    if !path.symlink_metadata().is_ok_and(|m| m.is_dir()) {
        return Err(INVALID);
    }
    let info = property_list(path)?;
    let orientations = Orientations::read(&info, profile)?;
    let string = |key: &str| {
        info.get(key)
            .and_then(Plist::as_string)
            .filter(|s| !s.is_empty())
            .ok_or(INVALID)
    };
    let executable = string("CFBundleExecutable")?.to_owned();
    let bundle = string("CFBundleIdentifier")?.to_owned();
    if !matches!(
        Path::new(&executable).components().next(),
        Some(Component::Normal(_))
    ) || executable.contains('/')
        || executable.contains('\0')
        || !bundle
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return Err(INVALID);
    }
    if string("CFBundlePackageType")? != "APPL"
        || !info
            .get("CFBundleSupportedPlatforms")
            .and_then(Plist::as_array)
            .is_some_and(|values| {
                values
                    .iter()
                    .any(|v| v.as_string() == Some("iPhoneSimulator"))
            })
    {
        return Err(Error("unsupported"));
    }

    let mut manifest = Sha256::new();
    let mut minimum = None;
    let mut images = 0;
    storage::visit(path, |relative, file, directory| {
        let name = relative.as_os_str().as_encoded_bytes();
        manifest.update([directory as u8]);
        manifest.update((name.len() as u64).to_le_bytes());
        manifest.update(name);
        if !directory {
            let md = file.metadata()?;
            manifest.update(md.len().to_le_bytes());
            manifest.update((md.mode() & 0o111).to_le_bytes());
            if let Some(image) = macho::inspect(file, md.len())? {
                images += 1;
                if relative == Path::new(&executable) {
                    if !image.executable || md.mode() & 0o111 == 0 {
                        return Err(INVALID);
                    }
                    minimum = Some(image.minimum);
                }
            }
            file.rewind()?;
            let mut buffer = [0; 64 * 1024];
            loop {
                let count = file.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                manifest.update(&buffer[..count]);
            }
        }
        Ok(())
    })?;
    if !Path::new("/usr/bin/codesign").is_file() || !Path::new("/System/iOSSupport").is_dir() {
        return Err(Error("missing_prerequisite"));
    }
    // Keep the list out of the public description and lifecycle record.
    // Initial delivery requires a scene. Ordinary launches remain unaffected.
    let scene_schemes = if info
        .get("UIApplicationSceneManifest")
        .is_some_and(|v| v.as_dictionary().is_some())
    {
        info.get("CFBundleURLTypes")
            .and_then(Plist::as_array)
            .into_iter()
            .flatten()
            .filter_map(|v| v.as_dictionary()?.get("CFBundleURLSchemes")?.as_array())
            .flatten()
            .filter_map(Plist::as_string)
            .filter(|s| {
                s.len() < 2048
                    && !s.contains(':')
                    && appsim::wire::custom_scheme(&format!("{s}:")).is_ok()
            })
            .map(str::to_owned)
            .collect()
    } else {
        Vec::new()
    };
    Ok(Inspection {
        scene_schemes,
        build: format!("{:x}", manifest.finalize()),
        bundle,
        executable,
        minimum: minimum.ok_or(INVALID)?,
        images,
        orientations,
    })
}

fn stage(source: &Path, staging: &Path) -> Result<()> {
    fs::create_dir(staging)?;
    storage::visit(source, |relative, file, directory| {
        let dst = staging.join(relative);
        if directory {
            fs::create_dir(dst)?;
        } else {
            let mode = file.metadata()?.mode() & 0o111;
            let mut copy = storage::create(&dst, false)?;
            std::io::copy(file, &mut copy)?;
            use std::os::unix::fs::PermissionsExt;
            copy.set_permissions(fs::Permissions::from_mode(0o600 | mode))?;
        }
        Ok(())
    })
}

pub fn prepare(
    source: &Path,
    base: &Path,
    run: &Instance,
    mut sign: impl FnMut(&Path) -> Result<()>,
) -> Result<Orientations> {
    let staging = base.join("input");
    if base.starts_with(source.canonicalize()?) {
        return Err(INVALID);
    }
    stage(source, &staging)?;
    let actual = inspect(&staging, run.profile)?;
    if actual.build != run.build
        || actual.bundle != run.bundle
        || actual.executable != run.executable
    {
        return Err(Error("build_changed"));
    }
    let converted = base.join("prepared.app");
    fs::create_dir(&converted)?;
    let mut nested = Vec::new();
    storage::visit(&staging, |relative, file, directory| {
        if matches!(
            relative.iter().next().and_then(|v| v.to_str()),
            Some("PlugIns" | "Extensions" | "AppClips" | "Watch")
        ) || relative.iter().any(|v| v == "_CodeSignature")
            || relative == Path::new("Info.plist")
        {
            return Ok(());
        }
        let dst = converted.join(relative);
        if directory {
            fs::create_dir(dst)?;
        } else if let Some(image) = macho::inspect(file, file.metadata()?.len())? {
            image.convert(file, &dst)?;
            if relative != Path::new(&run.executable) {
                let framework = dst
                    .ancestors()
                    .find(|p| p.extension().is_some_and(|ext| ext == "framework"));
                nested.push(framework.unwrap_or(&dst).to_owned());
            }
        } else {
            file.rewind()?;
            storage::copy(file, &dst)?;
        }
        Ok(())
    })?;
    let mut info = property_list(&staging)?;
    info.insert("CFBundleIdentifier".into(), run.prepared_bundle_id().into());
    info.insert(
        "CFBundleSupportedPlatforms".into(),
        Plist::Array(vec!["MacOSX".into()]),
    );
    let family = if run.profile.is_tablet() {
        2_i64
    } else {
        1_i64
    };
    info.insert("UIDeviceFamily".into(), Plist::Array(vec![family.into()]));
    info.insert("LSUIElement".into(), true.into());
    Plist::Dictionary(info)
        .to_file_binary(converted.join("Info.plist"))
        .map_err(|_| INVALID)?;
    nested.sort();
    nested.dedup();
    nested.sort_by_key(|p| std::cmp::Reverse(p.components().count()));
    for item in nested {
        sign(&item)?;
    }
    let bin = base.join("bin");
    private_dir(&bin)?;
    sign(&converted)?;
    fs::remove_dir_all(staging)?;
    storage::write_new(&bin.join("agent.dylib"), AGENT, true)?;
    storage::write_new(&bin.join("launcher"), LAUNCHER, true)?;
    let app = base.join("app.app");
    fs::rename(converted, &app)?;
    Ok(actual.orientations)
}
