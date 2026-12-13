use crate::store::Rect;
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SnapAction {
    LeftHalf,
    RightHalf,
    TopHalf,
    BottomHalf,
    Maximize,
    ToggleThird,
    ToggleTwoThirds,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Side {
    Left,
    Right,
}

#[derive(Default)]
pub struct SnapState {
    last_toggle: HashMap<u32, (SnapAction, Side)>,
    pre_snap_frame: HashMap<u32, Rect>,
}

const TOLERANCE: f64 = 12.0;

fn near(a: f64, b: f64) -> bool {
    (a - b).abs() <= TOLERANCE
}

pub fn frames_match(a: Rect, b: Rect) -> bool {
    near(a.x, b.x) && near(a.y, b.y) && near(a.w, b.w) && near(a.h, b.h)
}

pub fn rect_for(kind: &str, sf: Rect) -> Rect {
    let half_w = (sf.w / 2.0).floor();
    let half_h = (sf.h / 2.0).floor();
    let third_w = (sf.w / 3.0).floor();
    let two_thirds_w = sf.w - third_w;

    match kind {
        "left" => Rect { x: sf.x, y: sf.y, w: half_w, h: sf.h },
        "right" => Rect { x: sf.x + half_w, y: sf.y, w: sf.w - half_w, h: sf.h },
        "top" => Rect { x: sf.x, y: sf.y, w: sf.w, h: half_h },
        "bottom" => Rect { x: sf.x, y: sf.y + half_h, w: sf.w, h: sf.h - half_h },
        "leftThird" => Rect { x: sf.x, y: sf.y, w: third_w, h: sf.h },
        "rightThird" => Rect { x: sf.x + sf.w - third_w, y: sf.y, w: third_w, h: sf.h },
        "leftTwoThirds" => Rect { x: sf.x, y: sf.y, w: two_thirds_w, h: sf.h },
        "rightTwoThirds" => Rect { x: sf.x + sf.w - two_thirds_w, y: sf.y, w: two_thirds_w, h: sf.h },
        _ => sf,
    }
}

impl SnapState {
    pub fn compute_target(
        &mut self,
        win_id: u32,
        cur_frame: Rect,
        cur_screen: Rect,
        west_screen: Option<Rect>,
        east_screen: Option<Rect>,
        action: SnapAction,
    ) -> Rect {
        match action {
            SnapAction::ToggleThird | SnapAction::ToggleTwoThirds => {
                let (left_k, right_k) = if action == SnapAction::ToggleThird {
                    ("leftThird", "rightThird")
                } else {
                    ("leftTwoThirds", "rightTwoThirds")
                };
                let left_rect = rect_for(left_k, cur_screen);
                let right_rect = rect_for(right_k, cur_screen);

                let prev = self.last_toggle.get(&win_id).copied();
                let is_at_left = frames_match(cur_frame, left_rect)
                    || matches!(prev, Some((act, Side::Left)) if act == action && near(cur_frame.x, left_rect.x));

                let next_side = if is_at_left { Side::Right } else { Side::Left };
                self.last_toggle.insert(win_id, (action, next_side));
                if next_side == Side::Right { right_rect } else { left_rect }
            }
            _ => {
                let kind = match action {
                    SnapAction::LeftHalf => "left",
                    SnapAction::RightHalf => "right",
                    SnapAction::TopHalf => "top",
                    SnapAction::BottomHalf => "bottom",
                    SnapAction::Maximize => "max",
                    _ => "max",
                };
                let mut target = rect_for(kind, cur_screen);
                if frames_match(cur_frame, target) {
                    if action == SnapAction::Maximize {
                        if let Some(orig) = self.pre_snap_frame.remove(&win_id) {
                            self.last_toggle.remove(&win_id);
                            return orig;
                        }
                    } else if action == SnapAction::LeftHalf {
                        if let Some(west) = west_screen {
                            target = rect_for("right", west);
                        }
                    } else if action == SnapAction::RightHalf {
                        if let Some(east) = east_screen {
                            target = rect_for("left", east);
                        }
                    }
                } else {
                    self.pre_snap_frame.entry(win_id).or_insert(cur_frame);
                }
                self.last_toggle.remove(&win_id);
                target
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn toggles_left_and_right_thirds_and_wraps_displays() {
        let mut st = SnapState::default();
        let scr = Rect { x: 0.0, y: 25.0, w: 1920.0, h: 1175.0 };
        let east = Rect { x: 1920.0, y: 0.0, w: 2560.0, h: 1440.0 };

        let r1 = st.compute_target(42, Rect { x: 100.0, y: 100.0, w: 800.0, h: 600.0 }, scr, None, Some(east), SnapAction::ToggleThird);
        assert_eq!(r1.x, 0.0);
        assert_eq!(r1.w, 640.0);

        let r2 = st.compute_target(42, r1, scr, None, Some(east), SnapAction::ToggleThird);
        assert_eq!(r2.x, 1280.0);
        assert_eq!(r2.w, 640.0);

        let rh1 = st.compute_target(42, r2, scr, None, Some(east), SnapAction::RightHalf);
        assert_eq!(rh1.x, 960.0);
        let rh2 = st.compute_target(42, rh1, scr, None, Some(east), SnapAction::RightHalf);
        assert_eq!(rh2.x, 1920.0);
        assert_eq!(rh2.w, 1280.0);

        // Maximize then press Maximize again -> restores original pre-snap frame
        let orig = Rect { x: 120.0, y: 140.0, w: 720.0, h: 520.0 };
        let m1 = st.compute_target(99, orig, scr, None, None, SnapAction::Maximize);
        assert_eq!(m1.w, scr.w);
        let m2 = st.compute_target(99, m1, scr, None, None, SnapAction::Maximize);
        assert!(frames_match(m2, orig));
    }
}
