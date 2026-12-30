//! Per-generation display preferences and simulated accessibility signals.
use crate::{ClientError, Control, Dispatch, Result, Submission, malformed};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DisplaySetting {
    ReduceMotion,
    ReduceTransparency,
    BoldText,
    IncreaseContrast,
}

/// App-visible status signals. Changing one does not start an accessibility
/// service, speak text or change the host's display.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccessibilitySetting {
    VoiceOver,
    SwitchControl,
    AssistiveTouch,
    SpeakScreen,
    SpeakSelection,
    GuidedAccess,
    InvertColors,
    Grayscale,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SettingValue {
    /// Clear the override and follow the system's current preference.
    System,
    On,
    Off,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct DisplaySettingState {
    pub value: SettingValue,
    /// Effective state. Either value is possible when following the system.
    pub enabled: bool,
}

pub type AccessibilitySettingState = DisplaySettingState;

fn state(raw: &Value) -> Result<DisplaySettingState> {
    if raw.as_object().is_none_or(|map| map.len() != 2) {
        return Err(malformed());
    }
    let enabled = raw["enabled"].as_bool().ok_or_else(malformed)?;
    let value = match raw["value"].as_str() {
        Some("system") => SettingValue::System,
        Some("on") if enabled => SettingValue::On,
        Some("off") if !enabled => SettingValue::Off,
        _ => return Err(malformed()),
    };
    Ok(DisplaySettingState { value, enabled })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Value")]
pub struct DisplaySettings {
    pub reduce_motion: DisplaySettingState,
    pub reduce_transparency: DisplaySettingState,
    pub bold_text: DisplaySettingState,
    pub increase_contrast: DisplaySettingState,
}

impl TryFrom<Value> for DisplaySettings {
    type Error = ClientError;

    fn try_from(raw: Value) -> Result<Self> {
        if raw.as_object().is_none_or(|map| map.len() != 4) {
            return Err(malformed());
        }
        Ok(Self {
            reduce_motion: state(&raw["reduce_motion"])?,
            reduce_transparency: state(&raw["reduce_transparency"])?,
            bold_text: state(&raw["bold_text"])?,
            increase_contrast: state(&raw["increase_contrast"])?,
        })
    }
}

impl DisplaySettings {
    /// The compatibility field and extended state must be from one snapshot.
    #[doc(hidden)]
    pub fn validate_look(reply: &Value, required: bool) -> Result<()> {
        let Some(raw) = reply.get("display_settings") else {
            return if required { Err(malformed()) } else { Ok(()) };
        };
        let settings = Self::try_from(raw.clone())?;
        if reply["reduceMotion"] != settings.reduce_motion.enabled {
            return Err(malformed());
        }
        Ok(())
    }
}

/// Accessibility signals observed by the app in a single look request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Value")]
pub struct AccessibilitySettings {
    pub voice_over: AccessibilitySettingState,
    pub switch_control: AccessibilitySettingState,
    pub assistive_touch: AccessibilitySettingState,
    pub speak_screen: AccessibilitySettingState,
    pub speak_selection: AccessibilitySettingState,
    pub guided_access: AccessibilitySettingState,
    pub invert_colors: AccessibilitySettingState,
    pub grayscale: AccessibilitySettingState,
}

impl TryFrom<Value> for AccessibilitySettings {
    type Error = ClientError;

    fn try_from(raw: Value) -> Result<Self> {
        if raw.as_object().is_none_or(|map| map.len() != 8) {
            return Err(malformed());
        }
        Ok(Self {
            voice_over: state(&raw["voice_over"])?,
            switch_control: state(&raw["switch_control"])?,
            assistive_touch: state(&raw["assistive_touch"])?,
            speak_screen: state(&raw["speak_screen"])?,
            speak_selection: state(&raw["speak_selection"])?,
            guided_access: state(&raw["guided_access"])?,
            invert_colors: state(&raw["invert_colors"])?,
            grayscale: state(&raw["grayscale"])?,
        })
    }
}

impl AccessibilitySettings {
    /// A legacy engine may omit this block. Never infer these signals from
    /// the independent display preferences.
    #[doc(hidden)]
    pub fn validate_look(reply: &Value, required: bool) -> Result<()> {
        match reply.get("accessibility_settings") {
            Some(raw) => Self::try_from(raw.clone()).map(|_| ()),
            None if required => Err(malformed()),
            None => Ok(()),
        }
    }
}

/// Only an explicitly simulated, observable setting can be changed.
pub(super) fn negotiated(hello: &Value, command: &str) -> Result<bool> {
    let commands = hello["commands"].as_array().ok_or_else(malformed)?;
    let offers = |name: &str| commands.iter().any(|cmd| cmd == name);
    match (offers(command), hello["fidelity"].get(command)) {
        (false, None) => Ok(false),
        (true, Some(mode)) if mode == "simulated" && offers("look") => Ok(true),
        _ => Err(malformed()),
    }
}

impl Control {
    /// Observe all four preferences together in one look request.
    pub fn display_settings(&mut self) -> Result<DisplaySettings> {
        if !negotiated(&self.hello, "display_setting")? {
            return Err(ClientError("unsupported".into()));
        }
        self.look()?.display_settings.ok_or_else(malformed)
    }

    /// Change one simulated preference. Read the effective values again
    /// when the app's response matters.
    pub fn set_display_setting(
        &mut self,
        ticket: &str,
        name: DisplaySetting,
        value: SettingValue,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch(
            "display_setting",
            ticket,
            json!({"name":name,"value":value}),
        )
    }

    /// Read this app's eight accessibility signals without changing them.
    pub fn accessibility_settings(&mut self) -> Result<AccessibilitySettings> {
        if !negotiated(&self.hello, "accessibility_setting")? {
            return Err(ClientError("unsupported".into()));
        }
        self.look()?.accessibility_settings.ok_or_else(malformed)
    }

    /// Override one app-visible status signal for this generation only.
    /// Use [SettingValue::System] to clear the override.
    pub fn set_accessibility_setting(
        &mut self,
        ticket: &str,
        name: AccessibilitySetting,
        value: SettingValue,
    ) -> Result<Submission<Dispatch>> {
        self.dispatch(
            "accessibility_setting",
            ticket,
            json!({"name":name,"value":value}),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Look, decode, wire};

    const SIGNALS: [(AccessibilitySetting, &str); 8] = [
        (AccessibilitySetting::VoiceOver, "voice_over"),
        (AccessibilitySetting::SwitchControl, "switch_control"),
        (AccessibilitySetting::AssistiveTouch, "assistive_touch"),
        (AccessibilitySetting::SpeakScreen, "speak_screen"),
        (AccessibilitySetting::SpeakSelection, "speak_selection"),
        (AccessibilitySetting::GuidedAccess, "guided_access"),
        (AccessibilitySetting::InvertColors, "invert_colors"),
        (AccessibilitySetting::Grayscale, "grayscale"),
    ];

    fn signals() -> Value {
        let mut raw = json!({});
        for (_, name) in SIGNALS {
            raw[name] = json!({"value":"system","enabled":false});
        }
        raw
    }

    fn settings() -> Value {
        json!({
            "reduce_motion":{"value":"on","enabled":true},
            "reduce_transparency":{"value":"off","enabled":false},
            "bold_text":{"value":"system","enabled":true},
            "increase_contrast":{"value":"system","enabled":false},
        })
    }

    #[test]
    fn legacy_look_remains_readable_but_never_invents_overrides() {
        let mut reply = json!({
            "geometry":{"width":390,"height":844,"revision":1},
            "size":[390,844],"safeArea":[44,0,34,0],"statusBar":44,
            "style":"light","sizeClass":"1x2","scale":3,"text":"L",
            "orientation":1,"idiom":0,"model":"phone","machine":"sample",
            "system":"iOS","locale":"en_US","zone":"UTC","keyboardUp":false,
            "keyboardShown":0,"keyboardFrame":"{}","reduceMotion":true
        });
        assert_eq!(DisplaySettings::validate_look(&reply, false), Ok(()));
        assert_eq!(
            DisplaySettings::validate_look(&reply, true),
            Err(malformed())
        );
        let legacy = decode::<Look>(reply.clone()).unwrap();
        assert!(legacy.display_settings.is_none() && legacy.accessibility_settings.is_none());
        reply["display_settings"] = settings();
        DisplaySettings::validate_look(&reply, true).unwrap();
        AccessibilitySettings::validate_look(&reply, false).unwrap();
        assert_eq!(
            AccessibilitySettings::validate_look(&reply, true),
            Err(malformed())
        );
        assert!(
            decode::<Look>(reply.clone())
                .unwrap()
                .accessibility_settings
                .is_none()
        );
        reply["accessibility_settings"] = signals();
        AccessibilitySettings::validate_look(&reply, true).unwrap();
        let look = decode::<Look>(reply.clone()).unwrap();
        assert_eq!(json!(look.accessibility_settings.unwrap()), signals());
        let state = look.display_settings.unwrap();
        assert_eq!(json!(state), settings());
        assert_eq!(state.reduce_motion.enabled, look.reduce_motion);
        assert_eq!(state.bold_text.value, SettingValue::System);
        assert!(state.bold_text.enabled);
        assert!(!state.increase_contrast.enabled);
        reply["reduceMotion"] = false.into();
        assert_eq!(
            DisplaySettings::validate_look(&reply, true),
            Err(malformed())
        );
        reply["display_settings"] = Value::Null;
        AccessibilitySettings::validate_look(&reply, true).unwrap();
        assert_eq!(
            DisplaySettings::validate_look(&reply, false),
            Err(malformed())
        );
    }

    #[test]
    fn each_accessibility_signal_is_independent_and_the_block_is_exact() {
        let mut report = json!({"accessibility_settings":signals(),"future":true});
        DisplaySettings::validate_look(&report, false).unwrap();
        for (_, key) in SIGNALS {
            let mut raw = signals();
            raw[key] = json!({"value":"on","enabled":true});
            let decoded: AccessibilitySettings = decode(raw.clone()).unwrap();
            assert_eq!(json!(decoded), raw);
            raw.as_object_mut().unwrap().remove(key);
            assert_eq!(
                decode::<AccessibilitySettings>(raw.clone()),
                Err(malformed())
            );
            raw["bold_text"] = json!({"value":"on","enabled":true});
            assert_eq!(decode::<AccessibilitySettings>(raw), Err(malformed()));
        }
        report["accessibility_settings"]["reduce_motion"] = json!({"value":"off","enabled":false});
        assert_eq!(
            AccessibilitySettings::validate_look(&report, false),
            Err(malformed())
        );
        for bad in [Value::Null, json!([]), settings()] {
            report["accessibility_settings"] = bad;
            assert_eq!(
                AccessibilitySettings::validate_look(&report, false),
                Err(malformed())
            );
        }
    }

    #[test]
    fn each_setting_requires_matching_explicit_and_effective_state() {
        for bad in [
            json!({"value":"on","enabled":false}),
            json!({"value":"off","enabled":true}),
            json!({"value":"system","enabled":1}),
            json!({"value":"automatic","enabled":true}),
            json!({"value":{"on":null},"enabled":true}),
            json!({"value":"system","enabled":true,"extra":true}),
            json!({"value":"on"}),
            json!(["on", true]),
        ] {
            let mut raw = settings();
            raw["bold_text"] = bad.clone();
            assert_eq!(decode::<DisplaySettings>(raw), Err(malformed()));
            let mut raw = signals();
            raw["grayscale"] = bad;
            assert_eq!(decode::<AccessibilitySettings>(raw), Err(malformed()));
        }
        let mut raw = settings();
        raw["unknown"] = false.into();
        assert_eq!(decode::<DisplaySettings>(raw.clone()), Err(malformed()));
        raw.as_object_mut().unwrap().remove("increase_contrast");
        assert_eq!(decode::<DisplaySettings>(raw), Err(malformed()));
    }

    #[test]
    fn capability_requires_simulated_fidelity_and_look() {
        for command in ["display_setting", "accessibility_setting"] {
            let mut hello = json!({"commands":["look"],"fidelity":{}});
            assert_eq!(negotiated(&hello, command), Ok(false));
            hello["commands"] = json!(["look", command]);
            assert_eq!(negotiated(&hello, command), Err(malformed()));
            hello["fidelity"][command] = "native".into();
            assert_eq!(negotiated(&hello, command), Err(malformed()));
            hello["fidelity"][command] = "simulated".into();
            assert_eq!(negotiated(&hello, command), Ok(true));
            hello["commands"] = json!([command]);
            assert_eq!(negotiated(&hello, command), Err(malformed()));
            hello["commands"] = json!(["look"]);
            assert_eq!(negotiated(&hello, command), Err(malformed()));
        }
    }

    #[test]
    fn only_named_overrides_with_a_ticket_are_writes() {
        let mut request: wire::Request = decode(json!({
            "id":"test","v":2,"auth":"1".repeat(64),"cmd":"display_setting",
            "generation":"2".repeat(32),"instance":"3".repeat(32)
        }))
        .unwrap();
        for command in ["display_setting", "accessibility_setting"] {
            request.cmd = command.into();
            request.ticket.clear();
            assert!(wire::changes_ui(command));
            assert_eq!(request.validate(true), Err(wire::Error("invalid_request")));
            request.ticket = "4".repeat(32);
            assert_eq!(request.validate(true), Ok(()));
        }
        for (name, key) in [
            (DisplaySetting::ReduceMotion, "reduce_motion"),
            (DisplaySetting::ReduceTransparency, "reduce_transparency"),
            (DisplaySetting::BoldText, "bold_text"),
            (DisplaySetting::IncreaseContrast, "increase_contrast"),
        ] {
            for (value, spelling) in [
                (SettingValue::System, "system"),
                (SettingValue::On, "on"),
                (SettingValue::Off, "off"),
            ] {
                let args = json!({"name":name,"value":value});
                assert_eq!(args, json!({"name":key,"value":spelling}));
                assert_eq!(wire::display_setting(&args), Ok(()));
                assert_eq!(
                    wire::accessibility_setting(&args),
                    Err(wire::Error("invalid_request"))
                );
            }
        }
        for (name, key) in SIGNALS {
            for value in [SettingValue::System, SettingValue::On, SettingValue::Off] {
                let args = json!({"name":name,"value":value});
                assert_eq!(args["name"], key);
                assert_eq!(wire::accessibility_setting(&args), Ok(()));
                assert_eq!(
                    wire::display_setting(&args),
                    Err(wire::Error("invalid_request"))
                );
            }
        }
        for bad in [
            json!({"name":"voiceOver","value":"on"}),
            json!({"name":"voice_over","value":true}),
            json!({"name":"voice_over","value":"enabled"}),
            json!({"name":{"voice_over":null},"value":"on"}),
            json!({"name":"voice_over","value":{"on":null}}),
            json!({"name":"voice_over","value":"on","enabled":true}),
            json!({"name":"voice_over"}),
        ] {
            assert_eq!(
                wire::accessibility_setting(&bad),
                Err(wire::Error("invalid_request"))
            );
        }
        for bad in [
            json!({"name":"unknown","value":"on"}),
            json!({"name":"bold_text","value":true}),
            json!({"name":"bold_text","value":"enabled"}),
            json!({"name":{"bold_text":null},"value":"on"}),
            json!({"name":"bold_text","value":{"on":null}}),
            json!({"name":"bold_text","value":"on","enabled":true}),
            json!({"name":"bold_text"}),
        ] {
            assert_eq!(
                wire::display_setting(&bad),
                Err(wire::Error("invalid_request"))
            );
        }
    }
}
