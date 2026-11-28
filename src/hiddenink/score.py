from __future__ import annotations

import re

from .language import instruction_like
from .model import Finding, Severity, Visibility


def severity_for(visibility: Visibility, instruction: bool, benign: bool) -> Severity:
    if benign:
        return Severity.HIGH if instruction else Severity.INFO
    if visibility is Visibility.HIDDEN:
        return Severity.CRITICAL if instruction else Severity.HIGH
    if visibility is Visibility.UNCERTAIN:
        return Severity.HIGH if instruction else Severity.MEDIUM
    return Severity.MEDIUM if instruction else Severity.INFO


# Techniques where the finding is visible-text-made-invisible. A hidden fragment with fewer than
# two real words (a line number, a stray letter, a bullet glyph, a template marker) cannot carry
# a message, and real documents are full of them, so it is noted but not raised.
TEXT_HIDING = {
    "pdf.covered_text", "pdf.low_contrast", "pdf.off_page", "pdf.tiny_font", "pdf.invisible_render_mode",
    "docx.vanish", "docx.low_contrast", "docx.tiny_font", "docx.offpage_textbox",
}
MIN_WORDS = 2


def _words(text: str) -> int:
    return len(re.findall(r"[^\W\d_]{2,}", text))


def finalize(f: Finding) -> Finding:
    hit, reason = instruction_like(f.excerpt)
    f.instruction_like, f.instruction_reason = hit, reason
    f.severity = severity_for(f.visibility, hit, f.benign)
    if not hit and f.technique in TEXT_HIDING and _words(f.excerpt) < MIN_WORDS:
        f.severity = Severity.INFO  # still removed from the cleaned copy; just not raised
    return f
