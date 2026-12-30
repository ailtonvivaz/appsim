//! A silent, client-side simulation of focus traversal. It never changes
//! system accessibility settings or asks the host to speak.
use crate::{AnnouncementPage, ClientError, Control, Dispatch, Hit, Result, Submission, Tree};
use serde::{Deserialize, Serialize};
use std::{fmt, time::Duration};

/// Relative moves stop at the ends of the observed order.
#[derive(Debug, Copy, Clone, Eq, PartialEq)]
pub enum Direction {
    First,
    Next,
    Previous,
    Last,
}

/// One visible leaf. Treat the text as sensitive. Secure fields expose
/// no label, identifier, value or character count here.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct Focus {
    /// One-based position among visible leaves in this observation.
    pub position: usize,
    pub total: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    /// An identifier is only usable across observations when unique.
    pub unique_id: bool,
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    pub secure: bool,
    pub disabled: bool,
    pub selected: bool,
}

impl fmt::Debug for Focus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Focus")
            .field("position", &self.position)
            .field("total", &self.total)
            .field("secure", &self.secure)
            .finish_non_exhaustive()
    }
}

impl Focus {
    /// An English description with the app's own text in its original language.
    pub fn phrase(&self) -> String {
        let mut parts = Vec::new();
        if self.secure {
            parts.push("secure text field");
        } else {
            if let Some(label) = &self.label {
                parts.push(label);
            }
            if let Some(value) = &self.value
                && self.label.as_ref() != Some(value)
            {
                parts.push(value);
            }
            parts.push(match self.role.as_str() {
                "textField" => "text field",
                "searchField" => "search field",
                role => role,
            });
        }
        if self.selected {
            parts.push("selected");
        }
        if self.disabled {
            parts.push("disabled");
        }
        parts.join(", ")
    }
}

struct Anchor {
    focus: Focus,
    revision: String,
    geometry: u64,
    frame: [f64; 4],
    index: usize,
}

fn error(code: &str) -> ClientError {
    ClientError(code.into())
}

fn frame(node: &serde_json::Value) -> Result<[f64; 4]> {
    <[f64; 4]>::deserialize(&node["frame"]).map_err(|_| error("invalid_response"))
}

/// An index is meaningful only inside its own tree revision. Never resolve a
/// duplicate by label, nearest frame or first occurrence.
struct Order<'a> {
    tree: &'a Tree,
    indices: Vec<usize>,
}

impl<'a> Order<'a> {
    fn new(tree: &'a Tree) -> Result<Self> {
        if tree.partial {
            return Err(error("reader_partial"));
        }
        if tree.transitioning || tree.scrolling {
            return Err(error("reader_moving"));
        }
        let mut indices = Vec::new();
        for (index, node) in tree.nodes.iter().enumerate() {
            if ["disabled", "selected", "covered", "offscreen", "secure"]
                .iter()
                .any(|key| node.get(*key).is_some_and(|v| !v.is_boolean()))
                || ["label", "value", "id"]
                    .iter()
                    .any(|key| node.get(*key).is_some_and(|v| !v.is_string()))
                || node["role"].as_str().is_none_or(str::is_empty)
            {
                return Err(error("invalid_response"));
            }
            let [x, y, width, height] = frame(node)?;
            if node["role"] != "container"
                && node["offscreen"] != true
                && node["covered"] != true
                && width > 0.0
                && height > 0.0
                && tree
                    .geometry
                    .check_point(x + width / 2.0, y + height / 2.0)
                    .is_ok()
            {
                indices.push(index);
            }
        }
        Ok(Self { tree, indices })
    }

    fn lookup(&self, id: &str) -> Result<usize> {
        let mut found = self
            .tree
            .nodes
            .iter()
            .enumerate()
            .filter(|(_, node)| node["id"] == id);
        let (index, _) = found.next().ok_or_else(|| error("reader_not_found"))?;
        if found.next().is_some() {
            return Err(error("reader_ambiguous"));
        }
        self.indices
            .binary_search(&index)
            .map_err(|_| error("reader_hidden"))
    }

    fn at(&self, offset: usize) -> Result<Anchor> {
        let &index = self
            .indices
            .get(offset)
            .ok_or_else(|| error("reader_empty"))?;
        let node = &self.tree.nodes[index];
        let secure = node["secure"] == true;
        let text = |key: &str| {
            node[key]
                .as_str()
                .filter(|s| !secure && !s.trim().is_empty())
                .map(str::to_owned)
        };
        let id = text("id");
        let unique_id = id.as_ref().is_some_and(|id| self.lookup(id) == Ok(offset));
        let focus = Focus {
            position: offset + 1,
            total: self.indices.len(),
            id,
            unique_id,
            role: if secure {
                "textField".into()
            } else {
                text("role").ok_or_else(|| error("invalid_response"))?
            },
            label: text("label"),
            value: text("value"),
            secure,
            disabled: node["disabled"] == true,
            selected: node["selected"] == true,
        };
        Ok(Anchor {
            focus,
            revision: self.tree.revision.clone(),
            geometry: self.tree.geometry.revision,
            frame: frame(node)?,
            index,
        })
    }

    fn resolve(&self, prior: &Anchor) -> Result<Anchor> {
        let offset = if let Some(id) = prior.focus.id.as_deref().filter(|_| prior.focus.unique_id) {
            self.lookup(id).map_err(|_| error("reader_lost"))?
        } else if self.tree.revision == prior.revision {
            prior.focus.position - 1
        } else {
            return Err(error("reader_lost"));
        };
        let current = self.at(offset).map_err(|_| error("reader_lost"))?;
        if current.focus.role != prior.focus.role
            || current.focus.secure != prior.focus.secure
            || (!prior.focus.unique_id
                && (current.index != prior.index || current.focus != prior.focus))
        {
            return Err(error("reader_lost"));
        }
        Ok(current)
    }

    fn navigate(&self, prior: Option<&Anchor>, direction: Direction) -> Result<Anchor> {
        use Direction::*;
        let index = match (direction, prior) {
            (First, _) | (Next, None) => 0,
            (Last, _) | (Previous, None) => self.indices.len().saturating_sub(1),
            (Next | Previous, Some(anchor)) => {
                let position = self.resolve(anchor)?.focus.position;
                match direction {
                    Next if position < self.indices.len() => position,
                    Previous if position > 1 => position - 2,
                    _ => return Err(error("reader_boundary")),
                }
            }
        };
        self.at(index)
    }
}

/// Owns one authenticated control connection, one local focus and one
/// independent cursor into the app's opt-in announcement journal.
pub struct Reader {
    control: Control,
    anchor: Option<Anchor>,
    after: u64,
}

impl Reader {
    pub fn new(control: Control) -> Self {
        Self {
            control,
            anchor: None,
            after: 0,
        }
    }

    pub fn into_control(self) -> Control {
        self.control
    }

    /// Clear local focus only. This sends no command and never replays posts.
    pub fn reset(&mut self) {
        self.anchor = None;
    }

    fn containers(&self) -> bool {
        self.control.hello["supports_tree_containers"] == true
    }

    fn snapshot(&mut self) -> Result<Tree> {
        if self.containers() {
            self.control.tree_with_containers()
        } else {
            self.control.tree()
        }
    }

    fn observe(
        &mut self,
        select: impl FnOnce(&Order<'_>, Option<&Anchor>) -> Result<Anchor>,
    ) -> Result<Focus> {
        let tree = self.snapshot()?;
        let order = Order::new(&tree)?;
        let chosen = select(&order, self.anchor.as_ref());
        if let Err(e) = &chosen
            && e.0 == "reader_lost"
        {
            self.reset();
        }
        let anchor = chosen?;
        let focus = anchor.focus.clone();
        self.anchor = Some(anchor);
        Ok(focus)
    }

    /// With no focus, Next starts at the first leaf and Previous at the last.
    pub fn navigate(&mut self, direction: Direction) -> Result<Focus> {
        self.observe(|order, prior| order.navigate(prior, direction))
    }

    /// Select exactly one visible identifier. A failed explicit selection
    /// clears the old focus to avoid activating an unintended fallback.
    pub fn focus(&mut self, id: &str) -> Result<Focus> {
        self.reset();
        if id.trim().is_empty() || id.contains('\0') || id.encode_utf16().nth(8192).is_some() {
            return Err(error("invalid_request"));
        }
        self.observe(|order, _| order.at(order.lookup(id)?))
    }

    /// Read fresh content. A vanished or newly ambiguous anchor loses focus.
    pub fn read(&mut self) -> Result<Focus> {
        self.observe(|order, prior| order.resolve(prior.ok_or_else(|| error("reader_no_focus"))?))
    }

    /// Read up to 16 posts, advancing only on a successful read. The app
    /// must have opted in at launch and this connection must be a driver.
    /// The caller owns the returned text. The reader retains only the cursor.
    pub fn announcements(&mut self) -> Result<AnnouncementPage> {
        let page = self.control.announcements(self.after, 16)?;
        self.after = page.next;
        Ok(page)
    }

    fn confirm(&mut self, tree: &Tree) -> Result<Anchor> {
        let order = Order::new(tree)?;
        let prior = self
            .anchor
            .as_ref()
            .ok_or_else(|| error("reader_no_focus"))?;
        let current = match order.resolve(prior) {
            Ok(current) => current,
            Err(e) => {
                self.reset();
                return Err(e);
            }
        };
        if current.geometry != prior.geometry
            || current.frame != prior.frame
            || current.focus != prior.focus
        {
            return Err(error("reader_changed"));
        }
        Ok(current)
    }

    /// Wait for a stable target, verify the actual center recipient and
    /// submit a single touch. The timeout applies to the stability wait.
    /// A receipt confirms dispatch only. Observe the expected effect separately.
    pub fn activate(&mut self, ticket: &str, timeout: Duration) -> Result<Submission<Dispatch>> {
        if self.control.can_drive()? != Some(true) {
            return Err(error("denied"));
        }
        if !crate::wire::is_hex(ticket, 32) || timeout.is_zero() {
            return Err(error("invalid_request"));
        }
        let prior = self
            .anchor
            .as_ref()
            .ok_or_else(|| error("reader_no_focus"))?;
        let focus = &prior.focus;
        let id = focus
            .id
            .as_deref()
            .filter(|_| focus.unique_id)
            .ok_or_else(|| error("reader_unidentified"))?
            .to_owned();
        if focus.disabled
            || !matches!(
                focus.role.as_str(),
                "button" | "switch" | "link" | "textField" | "searchField"
            )
        {
            return Err(error("reader_inactive"));
        }
        // A vanished target must lose focus before the wait. Waiting first
        // might silently select a replacement that reuses its identifier.
        {
            let before = self.snapshot()?;
            self.confirm(&before)?;
        }
        let target = self.control.wait_for_target(&id, timeout)?;
        let (x, y) = (target.x, target.y);
        let hit = if self.containers() {
            self.control
                .hit_test_with_containers(&target.geometry, x, y)?
        } else {
            self.control.hit_test(&target.geometry, x, y)?
        };
        let current = self.confirm(&hit.tree)?;
        let [left, top, width, height] = current.frame;
        if hit.hit
            != (Hit::Exact {
                index: current.index as u32,
            })
            || (x, y) != (left + width / 2.0, top + height / 2.0)
        {
            return Err(error("reader_changed"));
        }
        self.control.tap(ticket, &hit.tree.geometry, x, y)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn tree(revision: u64, nodes: Value) -> Tree {
        Tree::parse(json!({
            "geometry":{"width":390,"height":844,"revision":1},
            "partial":false,"revision":format!("{revision:064x}"),"nodes":nodes
        }))
        .unwrap()
    }

    #[test]
    fn order_follows_the_tree_not_the_frames_and_stops_at_each_end() {
        use Direction::*;
        let snapshot = tree(
            1,
            json!([
                {"role":"container","id":"group","frame":[0,0,100,204]},
                {"role":"button","id":"a","label":"Abc","frame":[0,100,40,40]},
                {"role":"link","offscreen":true,"frame":[0,80,40,40]},
                {"role":"link","covered":true,"frame":[0,70,40,40]},
                {"role":"text","frame":[0,50,0,0]},
                {"role":"text","frame":[0,-100,50,40]},
                {"role":"switch","id":"b","label":"Beta","value":"On","disabled":true,
                 "selected":true,"frame":[0,10,40,40]}
            ]),
        );
        let order = Order::new(&snapshot).unwrap();
        let a = order.navigate(None, Next).unwrap();
        let b = order.navigate(Some(&a), Next).unwrap();
        assert_eq!(a.focus.total, 2);
        assert_eq!(a.focus.phrase(), "Abc, button");
        assert_eq!(b.focus.phrase(), "Beta, On, switch, selected, disabled");
        assert_eq!(order.navigate(Some(&b), First).unwrap().focus, a.focus);
        assert_eq!(order.navigate(Some(&a), Last).unwrap().focus, b.focus);
        assert_eq!(order.navigate(Some(&b), Previous).unwrap().focus, a.focus);
        assert_eq!(order.navigate(None, Previous).unwrap().focus, b.focus);
        for (from, direction) in [(&a, Previous), (&b, Next)] {
            assert_eq!(
                order.navigate(Some(from), direction).err().unwrap().0,
                "reader_boundary"
            );
        }
        assert_eq!(order.lookup("group").unwrap_err().0, "reader_hidden");
        assert_eq!(order.lookup("missing").unwrap_err().0, "reader_not_found");
    }

    #[test]
    fn only_unique_identity_follows_a_new_revision() {
        let mut nodes = json!([
            {"role":"text","id":"count","label":"0","frame":[0,0,30,30]},
            {"role":"button","id":"same","frame":[0,40,30,30]},
            {"role":"button","id":"same","frame":[0,80,30,30]},
            {"role":"button","frame":[0,120,30,30]}
        ]);
        let original = tree(1, nodes.clone());
        let order = Order::new(&original).unwrap();
        let count = order.at(0).unwrap();
        let duplicate = order.at(1).unwrap();
        let anonymous = order.at(3).unwrap();
        assert_eq!(order.lookup("same").unwrap_err().0, "reader_ambiguous");
        assert!(!duplicate.focus.unique_id);
        assert_eq!(
            order
                .navigate(Some(&duplicate), Direction::Next)
                .unwrap()
                .index,
            2
        );
        nodes[0]["label"] = json!("1");
        nodes.as_array_mut().unwrap().rotate_left(1);
        let updated = tree(2, nodes.clone());
        let fresh = Order::new(&updated).unwrap();
        let new_count = fresh.resolve(&count).unwrap();
        assert_eq!(new_count.index, 3);
        assert_eq!(new_count.focus.phrase(), "1, text");
        for stale in [&duplicate, &anonymous] {
            assert_eq!(fresh.resolve(stale).err().unwrap().0, "reader_lost");
        }
        for change in [
            json!({"role":"text","id":"count","covered":true}),
            json!({"role":"button","id":"count"}),
            json!({"role":"text","id":"new"}),
        ] {
            nodes[3] = change;
            nodes[3]["frame"] = json!([0, 0, 30, 30]);
            let changed = tree(3, nodes.clone());
            assert_eq!(
                Order::new(&changed)
                    .unwrap()
                    .resolve(&count)
                    .err()
                    .unwrap()
                    .0,
                "reader_lost"
            );
        }
    }

    #[test]
    fn secure_content_never_enters_a_focus_or_its_diagnostics() {
        let snapshot = tree(
            1,
            json!([
                {"role":"textField","secure":true,"frame":[0,0,120,44],"id":"private-id",
                 "label":"private-label","value":"private-value"},
                {"role":"text","frame":[0,50,80,30],"label":"private-display","value":"private-display"}
            ]),
        );
        let order = Order::new(&snapshot).unwrap();
        let secret = order.at(order.lookup("private-id").unwrap()).unwrap().focus;
        assert_eq!(secret.phrase(), "secure text field");
        assert!(!json!(secret).to_string().contains("private"));
        assert!(!secret.unique_id);
        let text = order.at(1).unwrap().focus;
        assert_eq!(text.phrase(), "private-display, text");
        assert!(!format!("{text:?}").contains("private"));
    }

    #[test]
    fn incomplete_or_moving_trees_are_distinct_from_empty_trees() {
        let mut snapshot = tree(1, json!([]));
        assert_eq!(
            Order::new(&snapshot)
                .unwrap()
                .navigate(None, Direction::Last)
                .err()
                .unwrap()
                .0,
            "reader_empty"
        );
        snapshot.partial = true;
        assert_eq!(Order::new(&snapshot).err().unwrap().0, "reader_partial");
        snapshot.partial = false;
        snapshot.transitioning = true;
        assert_eq!(Order::new(&snapshot).err().unwrap().0, "reader_moving");
        snapshot.transitioning = false;
        snapshot.scrolling = true;
        assert_eq!(Order::new(&snapshot).err().unwrap().0, "reader_moving");
    }
}
