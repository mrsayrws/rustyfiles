use std::cell::RefCell;
use std::ops::Range;
use std::rc::Rc;

use gpui_kit::{
    AbsoluteLength, AnyElement, App, AvailableSpace, Bounds, ContentMask, Context, Element, ElementId, Entity, GlobalElementId, Hsla,
    InspectorElementId, IntoElement, KeyDownEvent, LayoutId, ParentElement, Pixels, ShapedLine, SharedString, Style, TextAlign,
    TextRun, Window,
    base::input::{InputBaseState, InputModeKind},
    div, fill, point, relative, size,
};
use unicode_bidi::{BidiClass, BidiInfo, Level, bidi_class};
use unicode_segmentation::UnicodeSegmentation;

/// Right-to-Left Mark (`U+200F`, strong `R` class): ensures DirectWrite sets `DWRITE_READING_DIRECTION_RIGHT_TO_LEFT`
/// even when an Arabic UI string begins with Latin text or a product name (e.g. "ZIP لا يُخفي...").
const RLM: &str = "\u{200F}";
const RLE: &str = "\u{202B}";
const PDF: &str = "\u{202C}";
const LRI: &str = "\u{2066}";
const PDI: &str = "\u{2069}";

pub fn display_text(text: &str) -> String {
    if text.starts_with('\u{2067}') && text.ends_with('\u{2069}') {
        return text.to_owned();
    }
    if first_strong_is_rtl(text) {
        format!("\u{2067}{text}\u{2069}")
    } else {
        text.to_owned()
    }
}

/// Prepares a UI string for RTL rendering when it contains RTL script.
/// If a translated Arabic string begins with a Latin token (e.g. "ZIP ..." or "Ctrl+T ..."),
/// prepending RLM guarantees an RTL paragraph base direction in DirectWrite while keeping the
/// Latin token itself left-to-right.
pub fn ui_text(text: &str) -> String {
    if !has_rtl(text) || first_strong_is_rtl(text) || text.starts_with(RLM) {
        text.to_owned()
    } else {
        format!("{RLM}{text}")
    }
}

/// Wraps a left-to-right token (file path, URL, extension, drive letter, keyboard shortcut)
/// in a Unicode Left-to-Right Isolate so it stays readable inside RTL UI layouts.
pub fn ltr_isolate(text: &str) -> String {
    if text.is_empty() || (text.starts_with(LRI) && text.ends_with(PDI)) {
        text.to_owned()
    } else {
        format!("{LRI}{text}{PDI}")
    }
}

/// Multi-line paragraph element with proper RTL word wrapping and right alignment when Arabic/RTL
/// is active. GPUI's built-in `LineLayout::wrap` walks glyphs in left-to-right paint order, which
/// places the last words of an RTL sentence on the top line; this element cuts rows in logical
/// reading order and paints each row right-aligned. In LTR mode (or for LTR-only text), it returns
/// a plain `div().child(text)` with zero overhead.
pub fn paragraph(text: impl Into<SharedString>) -> AnyElement {
    let text: SharedString = text.into();
    if !crate::i18n::is_rtl() || !has_rtl(&text) {
        return div().child(text).into_any_element();
    }
    RtlParagraph::new(text).into_any_element()
}

struct RtlParagraphLaid {
    width: Option<Pixels>,
    rows: Vec<ShapedLine>,
    line_height: Pixels,
}

impl RtlParagraphLaid {
    fn matches(&self, width: Option<Pixels>) -> bool {
        match (self.width, width) {
            (Some(a), Some(b)) => (f32::from(a) - f32::from(b)).abs() < 0.5,
            (None, None) => !self.rows.is_empty(),
            _ => false,
        }
    }

    fn widest(&self) -> Pixels {
        self.rows.iter().map(|r| r.width()).fold(Pixels::ZERO, Pixels::max)
    }
}

struct RtlParagraph {
    text: SharedString,
    laid: Rc<RefCell<RtlParagraphLaid>>,
    shaping: Option<(TextRun, Pixels, Pixels)>,
}

impl RtlParagraph {
    fn new(text: SharedString) -> Self {
        Self {
            text,
            laid: Rc::new(RefCell::new(RtlParagraphLaid { width: None, rows: Vec::new(), line_height: Pixels::ZERO })),
            shaping: None,
        }
    }

    fn lay_out(text: &str, base: &TextRun, font_size: Pixels, line_height: Pixels, width: Option<Pixels>, window: &Window) -> RtlParagraphLaid {
        let ts = window.text_system().clone();
        let shape_plain = |range: Range<usize>| {
            let piece = &text[range];
            let run = TextRun { len: piece.len(), ..base.clone() };
            ts.shape_line(piece.to_owned().into(), font_size, &[run], None)
        };
        let ranges = crate::look::viewers::rtl_markdown::cut_rows(text, width.map_or(f32::MAX, f32::from), |r| f32::from(shape_plain(r).width()));
        let rows = ranges
            .into_iter()
            .map(|r| {
                let slice = &text[r];
                // RLM guarantees DirectWrite sees an RTL base direction even on rows starting with Latin/digits;
                // RLE..PDF keeps trailing punctuation and brackets on the visual left of the Arabic line.
                let piece = format!("{RLM}{RLE}{slice}{PDF}");
                let run = TextRun { len: piece.len(), ..base.clone() };
                ts.shape_line(piece.into(), font_size, &[run], None)
            })
            .collect();
        RtlParagraphLaid { width, rows, line_height }
    }
}

impl Element for RtlParagraph {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        None
    }

    fn request_layout(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, window: &mut Window, _: &mut App) -> (LayoutId, ()) {
        let style = window.text_style();
        let font_size = style.font_size.to_pixels(window.rem_size());
        let line_height = window.pixel_snap(style.line_height.to_pixels(font_size.into(), window.rem_size()));
        let base = style.to_run(0);
        let (text, laid, run) = (self.text.clone(), self.laid.clone(), base.clone());
        let mut layout_style = Style::default();
        layout_style.size.width = relative(1.).into();
        let id = window.request_measured_layout(layout_style, move |known, available, window, _| {
            let width = known.width.or(match available.width {
                AvailableSpace::Definite(w) => Some(w),
                _ => None,
            });
            if !laid.borrow().matches(width) {
                *laid.borrow_mut() = Self::lay_out(&text, &run, font_size, line_height, width, window);
            }
            let l = laid.borrow();
            size(width.unwrap_or_else(|| l.widest()), line_height * l.rows.len().max(1) as f32)
        });
        self.shaping = Some((base, font_size, line_height));
        (id, ())
    }

    fn prepaint(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, bounds: Bounds<Pixels>, _: &mut (), window: &mut Window, _: &mut App) {
        if let Some((base, font_size, line_height)) = &self.shaping
            && !self.laid.borrow().matches(Some(bounds.size.width))
        {
            *self.laid.borrow_mut() = Self::lay_out(&self.text, base, *font_size, *line_height, Some(bounds.size.width), window);
        }
    }

    fn paint(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, bounds: Bounds<Pixels>, _: &mut (), _: &mut (), window: &mut Window, cx: &mut App) {
        let laid = self.laid.borrow();
        let lh = laid.line_height;
        for (i, row) in laid.rows.iter().enumerate() {
            let origin = point(bounds.left(), bounds.top() + lh * i as f32);
            let _ = row.paint(origin, lh, TextAlign::Right, Some(bounds.size.width), window, cx);
        }
    }
}

/// The drive card capacity line with its free word between the two sizes. The line opens with the free size and its Latin unit is the first strong character. A plain line is then laid out left to right and the Arabic free word pulls the number and unit pairs apart. Each pair keeps its own left to right isolate here. The whole line takes a right to left isolate when the free word needs one so it reads in Arabic order. (issue 2588)
pub fn capacity_line(free: &str, free_word: &str, total: &str) -> String {
    if has_rtl(free_word) {
        format!("\u{2067}\u{2066}{free}\u{2069} {free_word} / \u{2066}{total}\u{2069}\u{2069}")
    } else {
        format!("{free} {free_word} / {total}")
    }
}

pub fn handle_key_down<T: 'static, M: InputModeKind>(
    state: &Entity<InputBaseState<M>>,
    ev: &KeyDownEvent,
    cx: &mut Context<T>,
) {
    let modifiers = &ev.keystroke.modifiers;
    if modifiers.control || modifiers.alt || modifiers.platform {
        return;
    }

    let key = match ev.keystroke.key.as_str() {
        "left" => VisualDirection::Left,
        "right" => VisualDirection::Right,
        _ => return,
    };
    let text = state.read(cx).value();
    let Some((range, reversed)) = move_selection(
        &text,
        state.read(cx).selected_range(),
        state.read(cx).cursor(),
        state.read(cx).is_selection_reversed(),
        key,
        modifiers.shift,
    ) else {
        return;
    };

    state.update(cx, |input, cx| {
        input.set_selected_range_with_direction(range, reversed, cx)
    });
    cx.stop_propagation();
}

#[derive(Clone, Copy)]
enum VisualDirection {
    Left,
    Right,
}

pub fn first_strong_is_rtl(text: &str) -> bool {
    text.chars()
        .find_map(|c| match bidi_class(c) {
            BidiClass::R | BidiClass::AL => Some(true),
            BidiClass::L => Some(false),
            _ => None,
        })
        .unwrap_or(false)
}

pub fn has_rtl(text: &str) -> bool {
    text.chars()
        .any(|c| matches!(bidi_class(c), BidiClass::R | BidiClass::AL))
}

fn visual_boundaries(text: &str) -> Vec<usize> {
    let base_level = if first_strong_is_rtl(text) {
        Level::rtl()
    } else {
        Level::ltr()
    };
    let bidi = BidiInfo::new(text, Some(base_level));
    if bidi.paragraphs.is_empty() {
        return vec![0];
    }
    let mut boundaries = Vec::with_capacity(text.len() + 1);
    for paragraph in &bidi.paragraphs {
        let mut line_end = paragraph.range.end;
        while line_end > paragraph.range.start {
            let Some(ch) = text[paragraph.range.start..line_end].chars().next_back() else {
                break;
            };
            if bidi_class(ch) == BidiClass::B {
                line_end -= ch.len_utf8();
            } else {
                break;
            }
        }
        let line_range = paragraph.range.start..line_end;
        if line_range.is_empty() {
            if boundaries.last() != Some(&line_range.start) {
                boundaries.push(line_range.start);
            }
            continue;
        }
        let levels = bidi.reordered_levels(paragraph, line_range.clone());
        let para_text = &text[line_range.clone()];
        let graphemes: Vec<(usize, usize, Level)> = para_text
            .grapheme_indices(true)
            .map(|(rel_start, grapheme)| {
                let start = line_range.start + rel_start;
                (start, start + grapheme.len(), levels[start])
            })
            .collect();
        let g_levels: Vec<Level> = graphemes.iter().map(|(_, _, level)| *level).collect();
        let order = BidiInfo::reorder_visual(&g_levels);

        for index in order {
            let (start, end, level) = graphemes[index];
            let pair = if level.is_rtl() {
                [end, start]
            } else {
                [start, end]
            };
            for boundary in pair {
                if boundaries.last() != Some(&boundary) {
                    boundaries.push(boundary);
                }
            }
        }
    }
    if boundaries.is_empty() {
        boundaries.push(0);
    }
    boundaries
}

fn move_selection(
    text: &str,
    range: Range<usize>,
    cursor: usize,
    reversed: bool,
    direction: VisualDirection,
    extend: bool,
) -> Option<(Range<usize>, bool)> {
    if !has_rtl(text) {
        return None;
    }

    let boundaries = visual_boundaries(text);
    let step = match direction {
        VisualDirection::Left => -1isize,
        VisualDirection::Right => 1,
    };

    if !extend && !range.is_empty() {
        let edge = boundaries
            .iter()
            .enumerate()
            .filter(|(_, offset)| range.start <= **offset && **offset <= range.end)
            .map(|(position, offset)| (position, *offset));
        let edge = match step {
            -1 => edge.min_by_key(|(position, _)| *position),
            _ => edge.max_by_key(|(position, _)| *position),
        }
        .map(|(_, offset)| offset)
        .unwrap_or(cursor);
        return Some((edge..edge, false));
    }

    let positions: Vec<usize> = boundaries
        .iter()
        .enumerate()
        .filter_map(|(i, offset)| (*offset == cursor).then_some(i))
        .collect();
    let position = if step < 0 {
        positions.iter().rev().copied().find(|i| *i > 0)
    } else {
        positions
            .iter()
            .copied()
            .find(|i| *i + 1 < boundaries.len())
    };
    let next = position
        .and_then(|i| i.checked_add_signed(step))
        .map(|i| boundaries[i])
        .unwrap_or(cursor);

    let anchor = if extend {
        if range.is_empty() {
            cursor
        } else if reversed {
            range.end
        } else {
            range.start
        }
    } else {
        next
    };
    let (start, end) = if extend {
        (anchor.min(next), anchor.max(next))
    } else {
        (next, next)
    };
    Some((start..end, extend && next < anchor))
}

/// The selection of a text box whose text has right-to-left letters, drawn by us (see [`selection_spans`]).
///
/// gpui-base paints a selection as one band from the x of its first byte to the x of its last (`layout_range_corners`,
/// through `x_for_index`). In right-to-left text reading order runs the other way on the screen, so F2 on
/// "מסמך חדש 2.png" lit only the "מ" beside ".png" although the whole name was selected (typing replaced all of it).
/// This wraps the box: under it, the selected letters are lit where they are drawn, and the toolkit's band is made clear
/// for that frame. Boxes without right-to-left letters are left to the toolkit as before.
pub fn selection<M: InputModeKind, E: IntoElement>(
    state: &Entity<InputBaseState<M>>,
    font_size: impl Into<AbsoluteLength>,
    input: E,
) -> RtlSelection<M> {
    RtlSelection { state: state.clone(), font_size: font_size.into(), child: input.into_any_element() }
}

pub struct RtlSelection<M: InputModeKind> {
    state: Entity<InputBaseState<M>>,
    /// The box's text size (the kit's box takes the size given to it, which its parent does not see).
    font_size: AbsoluteLength,
    child: AnyElement,
}

impl<M: InputModeKind> Element for RtlSelection<M> {
    type RequestLayoutState = ();
    type PrepaintState = ();

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        None
    }

    fn request_layout(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, window: &mut Window, cx: &mut App) -> (LayoutId, ()) {
        // (the box's own layout: this element adds none)
        (self.child.request_layout(window, cx), ())
    }

    fn prepaint(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, _: Bounds<Pixels>, _: &mut (), window: &mut Window, cx: &mut App) {
        self.child.prepaint(window, cx);
    }

    fn paint(&mut self, _: Option<&GlobalElementId>, _: Option<&InspectorElementId>, _: Bounds<Pixels>, _: &mut (), _: &mut (), window: &mut Window, cx: &mut App) {
        // (after the box's prepaint, which placed its text for this frame, and before its paint, so the band lies under the letters)
        if let Some((bands, view)) = self.bands(window, cx) {
            let color = gpui_kit::component::theme::Theme::global(cx).selection;
            // (a long name scrolled in its box: only the part inside the box)
            window.with_content_mask(Some(ContentMask { bounds: view }), |window| {
                for band in bands {
                    window.paint_quad(fill(band, color));
                }
            });
            let style = kit_input_style(Hsla { a: 0.001, ..color }, cx);
            self.state.update(cx, |s, _| s.set_editor_style(style));
        }
        self.child.paint(window, cx);
    }
}

impl<M: InputModeKind> RtlSelection<M> {
    /// Where the selected letters are drawn, in window coordinates, and the box's text area; `None` leaves the
    /// selection to the toolkit.
    fn bands(&self, window: &mut Window, cx: &App) -> Option<(Vec<Bounds<Pixels>>, Bounds<Pixels>)> {
        let s = self.state.read(cx);
        let text = s.value();
        let range = s.selected_range();
        // (the toolkit shows a selection only in the active window and while the box or its menu has the keyboard)
        if range.is_empty() || !has_rtl(&text) || !window.is_window_active() || !s.has_selection_focus(window, cx) {
            return None;
        }
        // The caret of this frame gives the line's place (scroll and alignment included): the toolkit puts it at the
        // line's origin plus `x_for_index(cursor)` of the same shaped line.
        let caret = s.prepaint_caret_geometry()?;
        let style = window.text_style();
        let run = TextRun { len: text.len(), font: style.font(), color: style.color, background_color: None, underline: None, strikethrough: None };
        let font_size = self.font_size.to_pixels(window.rem_size());
        let line = window.text_system().shape_line(text, font_size, &[run], None);
        let origin_x = caret.cursor_bounds().left() - line.x_for_index(s.cursor());
        let top = caret.cursor_bounds().center().y - caret.line_height() / 2.;
        let glyphs = line.runs.iter().flat_map(|r| r.glyphs.iter().map(|g| (g.index, g.position.x)));
        let bands = selection_spans(glyphs, line.width, range)
            .into_iter()
            .map(|span| Bounds::new(point(origin_x + span.start, top), size(span.end - span.start, caret.line_height())))
            .collect();
        Some((bands, caret.input_bounds()))
    }
}

/// The style gpui-component's `Input` gives its box on every render (gpui-component 0.9.0, `input.rs`), with another
/// selection colour: gpui-base offers no way to read the style back, only to set all of it.
fn kit_input_style(selection: Hsla, cx: &App) -> gpui_kit::base::input::InputEditorStyle {
    let t = gpui_kit::component::theme::Theme::global(cx);
    let hl = &t.highlight_theme;
    gpui_kit::base::input::InputEditorStyle {
        foreground: t.foreground,
        muted_foreground: t.muted_foreground,
        background: hl.style.editor_background.unwrap_or_else(|| t.input_background()),
        border: t.border,
        selection,
        caret: t.caret,
        diagnostics: gpui_kit::base::input::DiagnosticColors {
            error: hl.style.status.error(cx),
            warning: hl.style.status.warning(cx),
            info: hl.style.status.info(cx),
            hint: hl.style.status.hint(cx),
        },
        highlight_styles: hl.clone(),
        editor_invisible: hl.style.editor_invisible,
        editor_active_line: hl.style.editor_active_line,
        editor_gutter_background: hl.style.editor_gutter_background,
        // (a one-line box has nothing to fold)
        fold_icon_renderer: None,
    }
}

/// The x ranges (from the line's origin) where the glyphs of the byte range `range` are drawn, left to right, joined
/// where they touch.
///
/// `glyphs` are the shaped line's (byte index, left x) pairs. A glyph reaches to the next glyph's left edge on the
/// screen, or to the line's end: in a right-to-left run the shaper gives each glyph's left edge too, so this holds in
/// both directions without knowing the runs' levels.
fn selection_spans(glyphs: impl Iterator<Item = (usize, Pixels)>, width: Pixels, range: Range<usize>) -> Vec<Range<Pixels>> {
    let glyphs: Vec<(usize, Pixels)> = glyphs.collect();
    let mut edges: Vec<Pixels> = glyphs.iter().map(|(_, x)| *x).collect();
    edges.push(width);
    edges.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    edges.dedup();
    let mut spans: Vec<Range<Pixels>> = glyphs
        .iter()
        .filter(|(index, _)| range.contains(index))
        .map(|(_, x)| *x..edges.iter().copied().find(|e| e > x).unwrap_or(width))
        .filter(|span| span.end > span.start)
        .collect();
    spans.sort_by(|a, b| a.start.partial_cmp(&b.start).unwrap_or(std::cmp::Ordering::Equal));
    let mut joined: Vec<Range<Pixels>> = Vec::with_capacity(spans.len());
    for span in spans {
        match joined.last_mut() {
            Some(last) if span.start <= last.end => last.end = last.end.max(span.end),
            _ => joined.push(span),
        }
    }
    joined
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui_kit::px;

    /// (byte index, left x) of a line drawn with every glyph 10 px wide, given in the order the shaper lists them.
    fn line(order: &[usize]) -> Vec<(usize, Pixels)> {
        order.iter().enumerate().map(|(i, ix)| (*ix, px(10. * i as f32))).collect()
    }

    #[test]
    fn a_right_to_left_name_is_lit_where_its_letters_are_drawn() {
        // "אבג.png": the shaper lists the Hebrew run in reading order with its x running right to left
        // (bytes 0, 2, 4 drawn at 20, 10, 0), then ".png" left to right
        let glyphs = vec![(0, px(20.)), (2, px(10.)), (4, px(0.)), (6, px(30.)), (7, px(40.)), (8, px(50.)), (9, px(60.))];
        // the name without its extension: all three letters, one band (the toolkit drew only the "א", 20..30)
        assert_eq!(selection_spans(glyphs.clone().into_iter(), px(70.), 0..6), vec![px(0.)..px(30.)]);
        // one letter in the middle: where it is drawn
        assert_eq!(selection_spans(glyphs.clone().into_iter(), px(70.), 2..4), vec![px(10.)..px(20.)]);
        // the last letter and the extension, side by side in reading order but apart on the screen: two bands
        assert_eq!(selection_spans(glyphs.into_iter(), px(70.), 4..10), vec![px(0.)..px(10.), px(30.)..px(70.)]);
    }

    #[test]
    fn a_left_to_right_name_keeps_one_band_from_start_to_end() {
        let glyphs = line(&[0, 1, 2, 3, 4, 5]);
        assert_eq!(selection_spans(glyphs.clone().into_iter(), px(60.), 0..3), vec![px(0.)..px(30.)]);
        // the last glyph reaches the line's end
        assert_eq!(selection_spans(glyphs.into_iter(), px(60.), 4..6), vec![px(40.)..px(60.)]);
    }

    #[test]
    fn a_selection_split_by_the_screen_order_gives_two_bands() {
        // "ab אב": bytes 3 and 5 are drawn in the reverse order, a selection of "b א" lies in two places
        let glyphs = vec![(0, px(0.)), (1, px(10.)), (2, px(20.)), (3, px(40.)), (5, px(30.))];
        assert_eq!(selection_spans(glyphs.into_iter(), px(50.), 1..5), vec![px(10.)..px(30.), px(40.)..px(50.)]);
    }

    #[test]
    fn isolates_only_rtl_first_strong_display_text() {
        assert_eq!(display_text("سلام"), "\u{2067}سلام\u{2069}");
        assert_eq!(display_text("\u{2067}سلام\u{2069}"), "\u{2067}سلام\u{2069}");
        assert_eq!(display_text("Folder سلام"), "Folder سلام");
        assert_eq!(display_text("123 سلام"), "\u{2067}123 سلام\u{2069}");
    }

    #[test]
    fn a_capacity_line_keeps_each_size_with_its_unit_in_arabic() {
        assert_eq!(capacity_line("120 GB", "فارغ", "1.00 TB"), "\u{2067}\u{2066}120 GB\u{2069} فارغ / \u{2066}1.00 TB\u{2069}\u{2069}");
        assert_eq!(capacity_line("120 GB", "free", "1.00 TB"), "120 GB free / 1.00 TB");
    }

    #[test]
    fn horizontal_caret_moves_in_visual_order_for_rtl_and_mixed_text() {
        let arabic = "ابت";
        assert_eq!(visual_boundaries(arabic), vec![arabic.len(), 4, 2, 0]);
        assert_eq!(
            move_selection(
                arabic,
                arabic.len()..arabic.len(),
                arabic.len(),
                false,
                VisualDirection::Right,
                false
            ),
            Some((4..4, false))
        );

        let mixed = "a אב";
        let boundaries = visual_boundaries(mixed);
        assert_eq!(boundaries.first(), Some(&0));
        assert!(
            boundaries
                .iter()
                .all(|offset| mixed.is_char_boundary(*offset))
        );
        assert!(move_selection(mixed, 0..0, 0, false, VisualDirection::Right, false).is_some());

        let combining = "שָ";
        assert_eq!(visual_boundaries(combining), vec![combining.len(), 0]);

        // Multi-paragraph RTL text must keep each paragraph in logical top-to-bottom order
        // without duplicating newline offsets or inverting paragraph 2 ahead of paragraph 1.
        let multiline = "ابت\nجحخ";
        assert_eq!(visual_boundaries(multiline), vec![6, 4, 2, 0, 13, 11, 9, 7]);
    }

    #[test]
    fn ui_text_and_ltr_isolate_keep_bidi_direction_clear() {
        // Arabic starting with Latin gets RLM so DirectWrite sets an RTL paragraph base direction.
        let mixed = ui_text("ZIP لا يُخفي أسماء الملفات.");
        assert_eq!(unicode_bidi::get_base_direction(mixed.as_str()), unicode_bidi::Direction::Rtl);
        assert!(mixed.starts_with(RLM));

        // Pure Arabic already has RTL first strong character and stays clean.
        assert_eq!(ui_text("مجلد جديد"), "مجلد جديد");
        // Pure English is untouched.
        assert_eq!(ui_text("New folder"), "New folder");

        // Paths, extensions, and shortcuts stay isolated LTR.
        assert_eq!(ltr_isolate(r"C:\Users\OWNER\Downloads"), "\u{2066}C:\\Users\\OWNER\\Downloads\u{2069}");
        assert_eq!(ltr_isolate("Ctrl+Shift+P"), "\u{2066}Ctrl+Shift+P\u{2069}");
        assert_eq!(ltr_isolate(""), "");
    }

    #[test]
    fn shift_and_selection_keep_the_active_caret_endpoint() {
        let text = "אב";
        let (range, reversed) =
            move_selection(text, 0..0, 0, false, VisualDirection::Left, true).unwrap();
        assert_eq!(range, 0..2);
        assert!(!reversed);

        let (collapsed, reversed) =
            move_selection(text, 0..2, 2, false, VisualDirection::Left, false).unwrap();
        assert_eq!(collapsed, 2..2);
        assert!(!reversed);
    }
}
