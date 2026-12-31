# DocBoxServer [![ci](https://github.com/darroue/doc_box_server/actions/workflows/docker.yml/badge.svg)](https://github.com/darroue/doc_box_server/actions/workflows/docker.yml)

This code (Docker image) serves a [Grape](https://github.com/ruby-grape/grape) JSON API for working with documents and QR codes. Documents are processed with LibreOffice, pdftk, poppler and qpdf.

## This is still in active development and code is not final. I'm gonna produce TAGs once I'm satisfied with state of main branch.

## Currently working

All endpoints live under `/api/v1`:

* `POST /document/extract` - transcribe a PDF, JPEG or PNG via Claude, optionally extract data shaped by a JSON schema (see below)
* `POST /document/odt/fill` - fill an ODT template with data (optional attached files); the result is returned as DOCX
* `POST /document/odt/convert_to_pdf` - convert an ODT to PDF
* `POST /document/pdf/fields` - extract AcroForm text fields (name, page, rect) from a PDF template
* `POST /document/pdf/fill` - fill AcroForm fields and/or stamp text and image overlays, optionally flatten
* `POST /document/pdf/preview` - rasterize a PDF page to PNG
* `POST /qrcode/payment` - generate a payment QR code (PNG); `amount` takes up to 7 integer digits and at most 2 decimals with a dot, as a number or a string
* `POST /qrcode/text` - generate a QR code (PNG) from arbitrary text

## Text and data extraction

`POST /api/v1/document/extract` (multipart form) sends the document to the Anthropic API (Claude vision, through [RubyLLM](https://rubyllm.com)) and returns its transcription. **The document content leaves the server and is processed by Anthropic.**

Parameters:

* `file` (required) - a PDF, JPEG or PNG. The type is detected from the file's first bytes, not from its name or `Content-Type`.
* `schema` (optional) - a JSON Schema object as a JSON string, with `"type": "object"` at the top level. Only that is checked; the schema is not validated further. It is sent as an Anthropic structured output, so it must fit the JSON Schema subset that API supports (objects may need `"additionalProperties": false`); a schema the API rejects ends in `502`.

Response (200):

```json
{
  "text": "--- page 1 ---\n...\n--- page 2 ---\n...",
  "language": "cs",
  "uncertain": ["passages the model read but is not sure about"],
  "data": { "total": 1200, "due_date": null }
}
```

* `text` is a full, faithful transcription. Every page starts with a `--- page N ---` line (N from 1), also for a single image or a one-page PDF. Tables are Markdown tables, illegible parts are marked `[illegible]`.
* `language` is the ISO 639-1 code of the document's main language.
* `uncertain` lists passages read with low confidence (empty array when none).
* `data` is present only when `schema` was sent. It is shaped by the schema; a field that is not in the document or is illegible is `null`.

Errors are JSON `{"error": "..."}`:

* `400` - missing `file`, unsupported file type, or invalid `schema`
* `503` - `ANTHROPIC_API_KEY` is not configured
* `502` - the model call failed (API error, timeout, refusal, output cut off at `max_tokens`, or incomplete result)

Environment variables:

* `ANTHROPIC_API_KEY` - required for this endpoint only; the rest of the API works without it
* `ANTHROPIC_MODEL` - optional, defaults to `claude-haiku-5-5`

## Running

```sh
docker compose up --build
```

The API listens on port 3000 inside the container (`EXPOSE 3000`); publish it with `-p 3000:3000` when using plain `docker run`. The container starts Puma and a headless LibreOffice daemon via Foreman.

Created by ``Petr Radouš``
