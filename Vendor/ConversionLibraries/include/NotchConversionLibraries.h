// The C surface NotchFlow's file conversions use from the vendored libraries in
// this folder. Swift sees only what this header includes.

#ifndef NOTCH_CONVERSION_LIBRARIES_H
#define NOTCH_CONVERSION_LIBRARIES_H

#include <stddef.h>

#include "../libwebp/src/webp/encode.h"
#include "../libyaml/yaml.h"

/// GitHub-flavoured Markdown (tables, strikethrough, autolinks, task lists) to
/// an HTML fragment. `text` is UTF-8 and `length` bytes long. Raw HTML in the
/// source is passed through, so the result is untrusted. The caller frees the
/// NUL-terminated result with `free`; NULL means the text could not be parsed.
char *notch_markdown_to_html(const char *text, size_t length);

/// Replaces HTML entities (`&amp;`, `&#8212;`, `&eacute;`) in UTF-8 text. The
/// caller frees the NUL-terminated result with `free`.
char *notch_unescape_html(const char *text, size_t length);

#endif
