//! The daemon retains the layout with the live sessions. Pane IDs never
//! change during a reorder or get reused when a shell is removed.
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

pub(super) const MAX_PANES: usize = 8;

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Placement {
    Tab,
    Split,
    Below,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Layout {
    selected: u32,
    tabs: Vec<Tab>,
    #[cfg(target_os = "macos")]
    #[serde(skip_serializing_if = "Option::is_none")]
    window_size: Option<WindowSize>,
}

#[cfg(target_os = "macos")]
#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct WindowSize {
    width: u16,
    height: u16,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Tab {
    panes: Vec<u32>,
    focused: u32,
    // Read panes top to bottom within each column, then left to right.
    // Flat tabs keep their original encoding and one width per pane.
    weights: Vec<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    row_weights: Option<Vec<Vec<u32>>>,
}

fn mean(weights: &[u32]) -> u32 {
    // Both axes have at most eight weights of at most 1,000,000.
    let count = weights.len() as u32;
    (weights.iter().sum::<u32>() + count / 2) / count
}

impl Tab {
    fn new(id: u32) -> Self {
        Self { panes: vec![id], focused: id, weights: vec![1], row_weights: None }
    }

    fn valid_geometry(&self) -> bool {
        let valid = |weights: &[u32]| (1..=MAX_PANES).contains(&weights.len())
            && weights.iter().all(|weight| (1..=1_000_000).contains(weight));
        if !valid(&self.weights) { return false; }
        let Some(rows) = &self.row_weights else { return self.weights.len() == self.panes.len(); };
        rows.len() == self.weights.len() && rows.len() < self.panes.len()
            && rows.iter().all(|column| valid(column) && (column.len() > 1 || column[0] == 1))
            && rows.iter().map(Vec::len).sum::<usize>() == self.panes.len()
    }

    fn insert_below(&mut self, id: u32, relative_to: u32) -> Result<(), String> {
        let index = self.panes.iter().position(|&pane| pane == relative_to)
            .ok_or("The source pane is no longer in this tab.")?;
        let rows = self.row_weights.get_or_insert_with(|| vec![vec![1]; self.weights.len()]);
        let mut slot = index;
        for column in rows {
            if slot < column.len() {
                column.insert(slot + 1, mean(column));
                self.panes.insert(index + 1, id);
                self.focused = id;
                return Ok(());
            }
            slot -= column.len();
        }
        Err("Invalid workspace column.".into())
    }

    fn remove_panes(&mut self, remaining: &mut BTreeSet<u32>) {
        if !self.panes.iter().any(|id| remaining.contains(id)) { return; }
        let mut ids = self.panes.iter();
        let mut rows = Vec::new();
        let mut widths = Vec::new();
        for (index, &width) in self.weights.iter().enumerate() {
            let column = self.row_weights.as_ref().map_or(&[1][..], |all| &all[index]);
            let mut heights: Vec<_> = column.iter().zip(&mut ids)
                .filter_map(|(&height, id)| (!remaining.contains(id)).then_some(height)).collect();
            if heights.is_empty() { continue; }
            if heights.len() == 1 { heights[0] = 1; }
            widths.push(width);
            rows.push(heights);
        }
        self.panes.retain(|id| !remaining.remove(id));
        if widths.len() == 1 { widths[0] = 1; }
        self.weights = widths;
        self.row_weights = (self.weights.len() < self.panes.len()).then_some(rows);
    }
}

impl Layout {
    pub(super) fn new() -> Self {
        Self::with_tabs(vec![Tab::new(1)])
    }

    fn with_tabs(tabs: Vec<Tab>) -> Self {
        Self {
            selected: 1, tabs,
            #[cfg(target_os = "macos")]
            window_size: None,
        }
    }

    pub(super) fn has_stacks(&self) -> bool {
        self.tabs.iter().any(|tab| tab.row_weights.is_some())
    }

    /// Saving geometry cannot add, hide, duplicate or delete a live shell.
    pub(super) fn validate(&self, ids: impl Iterator<Item = u32>) -> Result<(), String> {
        #[cfg(target_os = "macos")]
        if let Some(size) = &self.window_size
            && (!(400..=16_384).contains(&size.width) || !(250..=16_384).contains(&size.height))
        {
            return Err("Invalid workspace window size.".into());
        }
        let mut missing: BTreeSet<_> = ids.collect();
        if !(1..=MAX_PANES).contains(&missing.len())
            || !(1..=MAX_PANES).contains(&self.tabs.len())
            || !self.tabs.iter().any(|tab| tab.focused == self.selected)
            || self.tabs.iter().any(|tab| {
                !(1..=MAX_PANES).contains(&tab.panes.len())
                    || !tab.valid_geometry()
                    || !tab.panes.contains(&tab.focused)
                    || tab.panes.iter().any(|id| !missing.remove(id))
            })
            || !missing.is_empty()
        {
            return Err("Invalid workspace layout. Include every pane exactly once.".into());
        }
        Ok(())
    }

    pub(super) fn adding(&self, id: u32, relative_to: u32, placement: Placement) -> Result<Self, String> {
        let mut next = self.clone();
        let index = next.tabs.iter().position(|tab| tab.panes.contains(&relative_to))
            .ok_or("The source pane is no longer in this workspace.")?;
        match placement {
            Placement::Tab => next.tabs.insert(index + 1, Tab::new(id)),
            Placement::Below => next.tabs[index].insert_below(id, relative_to)?,
            Placement::Split => {
                let tab = &mut next.tabs[index];
                tab.panes.push(id);
                tab.focused = id;
                tab.weights.push(mean(&tab.weights));
                if let Some(rows) = &mut tab.row_weights { rows.push(vec![1]); }
            }
        }
        next.selected = id;
        Ok(next)
    }

    pub(super) fn removing(&self, ids: &[u32]) -> Result<Self, String> {
        if ids.is_empty() || ids.len() >= MAX_PANES {
            return Err("Choose one or more panes and leave one open.".into());
        }
        let mut next = self.clone();
        let mut remaining: BTreeSet<_> = ids.iter().copied().collect();
        if ids.len() != remaining.len() {
            return Err("Choose one or more distinct panes and leave one open.".into());
        }
        let selected = next.tabs.iter().position(|tab| tab.focused == next.selected)
            .ok_or("Invalid workspace selection.")?;
        // Pick the next neighbour, falling back to the previous one. Do this
        // in the original order, before removing empty tabs shifts indices.
        for tab in &mut next.tabs {
            let index = tab.panes.iter().position(|id| *id == tab.focused)
                .ok_or("Invalid workspace pane focus.")?;
            if let Some(&focus) = tab.panes[index..].iter().chain(tab.panes[..index].iter().rev())
                .find(|id| !ids.contains(id))
            {
                tab.focused = focus;
            }
            tab.remove_panes(&mut remaining);
        }
        if !remaining.is_empty() {
            return Err("Choose existing panes and leave one open. End the workspace to stop all shells.".into());
        }
        next.selected = next.tabs[selected..].iter().chain(next.tabs[..selected].iter().rev())
            .find(|tab| !tab.panes.is_empty()).ok_or("Leave one pane open or end the workspace.")?.focused;
        next.tabs.retain(|tab| !tab.panes.is_empty());
        Ok(next)
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(try_from = "String")]
pub(super) enum Starter {
    Three,
    Five,
}

impl TryFrom<String> for Starter {
    type Error = &'static str;

    fn try_from(value: String) -> Result<Self, Self::Error> {
        match value.as_str() {
            "three" => Ok(Self::Three),
            "five" => Ok(Self::Five),
            _ => Err("Unknown workspace starter."),
        }
    }
}

impl Starter {
    pub(super) fn count(self) -> usize {
        match self { Self::Three => 3, Self::Five => 5 }
    }

    pub(super) fn layout(self) -> Layout {
        let ids: Vec<_> = (1..=self.count() as u32).collect();
        let tabs = ids.chunks(2).map(|panes| Tab {
            panes: panes.to_vec(), focused: panes[0], weights: vec![1; panes.len()], row_weights: None,
        }).collect();
        Layout::with_tabs(tabs)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vertical_split_preserves_both_axes_and_collapses_singletons() {
        let initial: Layout = serde_json::from_value(serde_json::json!({"selected":2, "tabs":[
            {"panes":[1,2,3],"focused":2,"weights":[3,6],"row_weights":[[4,7],[1]]}
        ]})).unwrap();
        initial.validate(1..=3).unwrap();
        let below = initial.adding(4, 1, Placement::Below).unwrap();
        assert_eq!(below.tabs[0].panes, [1, 4, 2, 3]);
        assert_eq!(below.tabs[0].weights, [3, 6]);
        assert_eq!(below.tabs[0].row_weights, Some(vec![vec![4, 6, 7], vec![1]]));
        assert_eq!((below.selected, below.tabs[0].focused), (4, 4));
        let split = below.adding(5, 1, Placement::Split).unwrap();
        assert_eq!(split.tabs[0].weights, [3, 6, 5]);
        assert_eq!(split.tabs[0].row_weights, Some(vec![vec![4, 6, 7], vec![1], vec![1]]));
        let other = split.adding(6, 3, Placement::Below).unwrap();
        let partial = other.removing(&[1, 3]).unwrap();
        assert_eq!(partial.tabs[0].panes, [4, 2, 6, 5]);
        assert_eq!(partial.tabs[0].row_weights, Some(vec![vec![6, 7], vec![1], vec![1]]));
        assert_eq!(partial.selected, 6);
        let flat = partial.removing(&[6, 2]).unwrap();
        assert_eq!(flat.selected, 5);
        assert_eq!(flat.tabs[0].weights, [3, 5]);
        assert!(serde_json::to_value(&flat).unwrap()["tabs"][0].get("row_weights").is_none());
    }

    #[test]
    fn every_eight_pane_grouping_survives_every_partial_close() {
        // Each of the seven gaps can start a new column or continue the last one.
        for columns in 0..128 {
            let mut layout = Layout::new();
            for id in 2..=8 {
                let placement = if columns & (1 << (id - 2)) == 0 { Placement::Below } else { Placement::Split };
                layout = layout.adding(id, id - 1, placement).unwrap();
            }
            layout.validate(1..=8).unwrap();
            for mask in 1..255 {
                let ids: Vec<u32> = (1..=8).filter(|id| mask & (1 << (id - 1)) != 0).collect();
                let kept: Vec<u32> = (1..=8).filter(|id| !ids.contains(id)).collect();
                let changed = layout.removing(&ids).unwrap();
                changed.validate(kept.iter().copied()).unwrap();
                assert_eq!(changed.tabs[0].panes, kept);
                assert_eq!(changed.selected, *kept.last().unwrap());
            }
        }
    }

    #[test]
    fn starter_has_equal_width_pairs_and_an_editable_last_tab() {
        for (starter, count) in [(Starter::Three, 3), (Starter::Five, 5)] {
            let layout = starter.layout();
            assert_eq!(layout.selected, 1);
            assert_eq!(starter.count(), count as usize);
            layout.validate(1..=count).unwrap();
            assert!(layout.validate(1..count).is_err());
            assert_eq!(layout.tabs.len(), (count as usize).div_ceil(2));
            for (tab, left) in layout.tabs.iter().zip((1..=count).step_by(2)) {
                let ids = if left < count { vec![left, left + 1] } else { vec![left] };
                assert_eq!(tab.panes, ids);
                assert_eq!(tab.focused, left);
                assert_eq!(tab.weights, vec![1; ids.len()]);
            }
            let next = layout.adding(count + 1, count, Placement::Split).unwrap();
            assert_eq!(next.selected, count + 1);
            next.validate(1..=count + 1).unwrap();
            let restored = next.removing(&[count + 1]).unwrap();
            assert_eq!(restored.selected, count);
            restored.validate(1..=count).unwrap();
        }
    }

    #[test]
    fn split_keeps_prior_ratios_and_rounds_the_new_weight_within_bounds() {
        for (left, right, mean) in [(3, 1, 2), (2, 5, 4), (1, 1, 1), (1_000_000, 999_999, 1_000_000)] {
            let mut initial = Starter::Three.layout();
            initial.tabs[0].weights = vec![left, right];
            let changed = initial.adding(4, 1, Placement::Split).unwrap();
            changed.validate(1..=4).unwrap();
            assert_eq!(changed.tabs[0].weights, vec![left, right, mean]);
            assert_eq!(changed.tabs[1].weights, vec![1]);
            assert_eq!(changed.removing(&[4]).unwrap().tabs[0].weights, initial.tabs[0].weights);
        }
    }

    #[test]
    fn layout_limit_applies_across_tabs() {
        let mut layout = Starter::Five.layout();
        for id in 6..=8 {
            layout = layout.adding(id, id - 1, Placement::Tab).unwrap();
            layout.validate(1..=id).unwrap();
        }
        let overflow = layout.adding(9, 8, Placement::Split).unwrap();
        assert!(overflow.validate(1..=9).is_err());
        let trimmed = layout.removing(&[1, 2, 3, 4, 5, 6, 7]).unwrap();
        assert_eq!(trimmed.selected, 8);
        trimmed.validate([8].into_iter()).unwrap();
    }

    #[test]
    fn removing_several_tabs_and_splits_selects_the_nearest_surviving_neighbour() {
        let mut layout = Layout::new();
        for id in 2..=5 { layout = layout.adding(id, id - 1, Placement::Tab).unwrap(); }
        layout.selected = 3;
        let mut next = layout.removing(&[1, 3]).unwrap();
        assert_eq!(next.selected, 4);
        for id in 6..=8 { next = next.adding(id, 4, Placement::Split).unwrap(); }
        next.tabs[1].weights = vec![1, 2, 3, 4];
        next.selected = 6;
        next.tabs[1].focused = 6;
        let split = next.removing(&[6, 7]).unwrap();
        assert_eq!(split.selected, 8);
        assert_eq!(split.tabs[1].weights, [1, 4]);
        assert_eq!(split.removing(&[8]).unwrap().selected, 4);
        assert_eq!(split.removing(&[4, 8, 5]).unwrap().selected, 2);
    }
}
