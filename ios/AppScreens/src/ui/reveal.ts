// Where an editor sheet scrolls so the field with the caret shows, as a plain rule. No React
// Native here, so tests can read it.

/** The space kept clear around a field that is scrolled into view. */
const margin = 12;

/**
 * The offset to scroll to, or null to stay. `room` is the height that shows between the title
 * and the button, `content` the height of all the fields.
 */
export function revealOffset(
  field: { y: number; height: number },
  view: { offset: number; room: number; content: number },
): number | null {
  // The keyboard can come up before the sheet has grown to make room for it. There is nowhere
  // to scroll to until then, and the sheet asks again once it has.
  if (view.room < field.height + margin) return null;
  const end = Math.max(0, view.content - view.room);
  const top = Math.max(0, field.y - margin);
  const bottom = field.y + field.height + margin - view.room;
  const wanted = view.offset < bottom ? bottom : view.offset > top ? top : view.offset;
  const offset = Math.min(Math.max(0, wanted), end);
  return offset === view.offset ? null : offset;
}

/** Only a keyboard docked to the bottom takes space away from the editor's button. */
export function keyboardCover(screenHeight: number, frame: { screenY: number; height: number }): number {
  if (frame.screenY + frame.height < screenHeight) return 0;
  return Math.max(0, screenHeight - frame.screenY);
}
