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
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Layout {
    selected: u32,
    tabs: Vec<Tab>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Tab {
    panes: Vec<u32>,
    focused: u32,
    weights: Vec<u32>,
}

impl Tab {
    fn new(id: u32) -> Self {
        Self { panes: vec![id], focused: id, weights: vec![1] }
    }
}

impl Layout {
    pub(super) fn new() -> Self {
        Self { selected: 1, tabs: vec![Tab::new(1)] }
    }

    /// Saving geometry cannot add, hide, duplicate or delete a live shell.
    pub(super) fn validate(&self, ids: impl Iterator<Item = u32>) -> Result<(), String> {
        let mut missing: BTreeSet<_> = ids.collect();
        if !(1..=MAX_PANES).contains(&self.tabs.len())
            || !self.tabs.iter().any(|tab| tab.focused == self.selected)
            || self.tabs.iter().any(|tab| {
                !(1..=MAX_PANES).contains(&tab.panes.len())
                    || tab.panes.len() != tab.weights.len()
                    || !tab.panes.contains(&tab.focused)
                    || tab.weights.iter().any(|weight| !(1..=1_000_000).contains(weight))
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
            Placement::Split => {
                let tab = &mut next.tabs[index];
                tab.panes.push(id);
                tab.focused = id;
                tab.weights = vec![1; tab.panes.len()];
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
            let mut weights = Vec::new();
            for (id, weight) in tab.panes.iter().zip(&tab.weights) {
                if !ids.contains(id) { weights.push(*weight); }
            }
            tab.panes.retain(|id| !remaining.remove(id));
            tab.weights = weights;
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

#[cfg(test)]
mod tests {
    use super::*;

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
