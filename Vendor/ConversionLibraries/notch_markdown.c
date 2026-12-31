// Bridges cmark-gfm's node and extension API to the single call NotchFlow needs.

#include "include/NotchConversionLibraries.h"

#include "cmark-gfm.h"
#include "cmark-gfm-core-extensions.h"
#include "buffer.h"
#include "houdini.h"

char *notch_markdown_to_html(const char *text, size_t length) {
  static const char *const names[] = {"table", "strikethrough", "autolink", "tasklist"};
  const int options = CMARK_OPT_UNSAFE | CMARK_OPT_VALIDATE_UTF8 | CMARK_OPT_FOOTNOTES;
  cmark_gfm_core_extensions_ensure_registered();

  cmark_parser *parser = cmark_parser_new(options);
  if (!parser) return NULL;
  for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    cmark_syntax_extension *extension = cmark_find_syntax_extension(names[i]);
    if (extension) cmark_parser_attach_syntax_extension(parser, extension);
  }

  cmark_parser_feed(parser, text, length);
  char *html = NULL;
  cmark_node *document = cmark_parser_finish(parser);
  if (document) {
    html = cmark_render_html(document, options, cmark_parser_get_syntax_extensions(parser));
    cmark_node_free(document);
  }
  cmark_parser_free(parser);
  return html;
}

char *notch_unescape_html(const char *text, size_t length) {
  if (length > INT32_MAX / 2) return NULL;
  cmark_strbuf buffer = CMARK_BUF_INIT(cmark_get_default_mem_allocator());
  houdini_unescape_html_f(&buffer, (const uint8_t *)text, (bufsize_t)length);
  return (char *)cmark_strbuf_detach(&buffer);
}
