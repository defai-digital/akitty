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
        if !(1..=MAX_PANES).contains(&missing.len())
            || !(1..=MAX_PANES).contains(&self.tabs.len())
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
                // Give the new pane the nearest mean share and preserve
                // every previous ratio. At most eight weights of 1,000,000.
                let count = tab.weights.len() as u32;
                let mean = (tab.weights.iter().sum::<u32>() + count / 2) / count;
                tab.panes.push(id);
                tab.focused = id;
                tab.weights.push(mean);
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
            panes: panes.to_vec(), focused: panes[0], weights: vec![1; panes.len()],
        }).collect();
        Layout { selected: 1, tabs }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
