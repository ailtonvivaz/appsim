//! Interpret the chosen device family's declaration in the verified input.
//! Neither another family nor the desktop host can expand its supported set.
use appsim::PhoneProfile;
use appsim::wire::{Error, Result};
use plist::Dictionary;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub enum Orientations {
    Portrait,
    LandscapeLeft,
    LandscapeRight,
    BothLeft,
    BothRight,
}

impl Orientations {
    pub fn read(info: &Dictionary, profile: PhoneProfile) -> Result<Self> {
        let (platform_family, family) = if profile.is_tablet() {
            (
                "UISupportedInterfaceOrientations-iphoneos~ipad",
                "UISupportedInterfaceOrientations~ipad",
            )
        } else {
            (
                "UISupportedInterfaceOrientations-iphoneos~iphone",
                "UISupportedInterfaceOrientations~iphone",
            )
        };
        let Some(value) = [
            platform_family,
            family,
            "UISupportedInterfaceOrientations-iphoneos",
            "UISupportedInterfaceOrientations",
        ]
        .iter()
        .find_map(|key| info.get(key)) else {
            // Preserve the existing two-axis profile for undeclared inputs.
            return Ok(Self::BothRight);
        };
        let mut portrait = false;
        let mut left = false;
        let mut right = false;
        for item in value.as_array().ok_or(Error("invalid_build"))? {
            match item.as_string().ok_or(Error("invalid_build"))? {
                "UIInterfaceOrientationPortrait" => portrait = true,
                "UIInterfaceOrientationLandscapeLeft" => left = true,
                "UIInterfaceOrientationLandscapeRight" => right = true,
                _ => {}
            }
        }
        match (portrait, left, right) {
            (true, _, true) => Ok(Self::BothRight),
            (true, true, false) => Ok(Self::BothLeft),
            (true, false, false) => Ok(Self::Portrait),
            (false, _, true) => Ok(Self::LandscapeRight),
            (false, true, false) => Ok(Self::LandscapeLeft),
            (false, false, false) => Err(Error("unsupported")),
        }
    }

    pub fn supported(self) -> &'static [&'static str] {
        match self {
            Self::Portrait => &["portrait"],
            Self::LandscapeLeft | Self::LandscapeRight => &["landscape"],
            Self::BothLeft | Self::BothRight => &["portrait", "landscape"],
        }
    }

    pub fn native(self) -> &'static str {
        match self {
            Self::Portrait => "portrait",
            Self::LandscapeLeft => "landscape-left",
            Self::LandscapeRight => "landscape-right",
            Self::BothLeft => "both-left",
            Self::BothRight => "both-right",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::Value;

    fn array(names: &[&str]) -> Value {
        Value::Array(
            names
                .iter()
                .map(|name| Value::from(format!("UIInterfaceOrientation{name}")))
                .collect(),
        )
    }

    #[test]
    fn select_phone_before_shared_and_ignore_tablet() {
        let mut info = Dictionary::new();
        let key = "UISupportedInterfaceOrientations";
        let phone = PhoneProfile::default();
        info.insert(format!("{key}~ipad"), array(&["LandscapeLeft"]));
        assert_eq!(
            Orientations::read(&info, phone).unwrap(),
            Orientations::BothRight
        );
        info.insert(key.into(), array(&["LandscapeLeft", "Portrait"]));
        assert_eq!(
            Orientations::read(&info, phone).unwrap(),
            Orientations::BothLeft
        );
        info.insert(
            format!("{key}~iphone"),
            array(&["Portrait", "PortraitUpsideDown"]),
        );
        assert_eq!(
            Orientations::read(&info, phone).unwrap(),
            Orientations::Portrait
        );
        info.insert(format!("{key}-iphoneos~iphone"), array(&["LandscapeLeft"]));
        assert_eq!(
            Orientations::read(&info, phone).unwrap(),
            Orientations::LandscapeLeft
        );
    }

    #[test]
    fn tablet_prefers_its_own_declarations_and_does_not_inherit_phone_keys() {
        let mut info = Dictionary::new();
        let key = "UISupportedInterfaceOrientations";
        let tablet = PhoneProfile::Pad11;
        info.insert(format!("{key}~iphone"), array(&["Portrait"]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap(),
            Orientations::BothRight
        );
        info.insert(key.into(), array(&["LandscapeLeft"]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap(),
            Orientations::LandscapeLeft
        );
        info.insert(format!("{key}-iphoneos"), array(&["LandscapeRight"]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap(),
            Orientations::LandscapeRight
        );
        info.insert(format!("{key}~ipad"), array(&["Portrait", "LandscapeLeft"]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap(),
            Orientations::BothLeft
        );
        info.insert(format!("{key}-iphoneos~ipad"), array(&["Portrait"]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap(),
            Orientations::Portrait
        );
        info.insert(format!("{key}-iphoneos~ipad"), array(&[]));
        assert_eq!(
            Orientations::read(&info, tablet).unwrap_err().0,
            "unsupported"
        );
        assert_eq!(
            Orientations::read(&info, PhoneProfile::PhoneLarge).unwrap(),
            Orientations::Portrait
        );
    }

    #[test]
    fn invalid_or_unrepresentable_does_not_request_a_default() {
        let mut info = Dictionary::new();
        let key = "UISupportedInterfaceOrientations";
        let phone = PhoneProfile::default();
        for values in [
            array(&[]),
            array(&["PortraitUpsideDown"]),
            array(&["Unknown"]),
        ] {
            info.insert(key.into(), values);
            assert_eq!(
                Orientations::read(&info, phone).unwrap_err().0,
                "unsupported"
            );
        }
        for item in [Value::Boolean(true), Value::Array(vec![false.into()])] {
            info.insert(key.into(), item);
            assert_eq!(
                Orientations::read(&info, phone).unwrap_err().0,
                "invalid_build"
            );
        }
    }
}
