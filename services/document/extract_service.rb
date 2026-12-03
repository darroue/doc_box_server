# frozen_string_literal: true

require 'json'
require 'logger'
require 'ruby_llm'

module Document
  # Sends a PDF/JPEG/PNG straight to Claude (vision) through RubyLLM and
  # returns a faithful transcription, plus structured `data` shaped by the
  # caller's JSON schema. The answer is a structured output whose schema
  # embeds the caller's schema under `data`.
  class ExtractService
    DEFAULT_MODEL = 'claude-haiku-5-5'
    MAX_TOKENS = 16_000
    SCHEMA_ERROR = 'schema must be a JSON Schema object with "type": "object"'

    MEDIA_TYPES = {
      '%PDF-'.b => 'application/pdf',
      "\xFF\xD8\xFF".b => 'image/jpeg',
      "\x89PNG\r\n\x1A\n".b => 'image/png'
    }.freeze

    SYSTEM_PROMPT = <<~PROMPT
      You transcribe documents. Answer with JSON matching the given schema.

      Rules for `text`:
      - Transcribe every page completely and faithfully, word for word. Do not summarize, do not classify the document type, do not add or guess content that is not in the document.
      - Write tables as Markdown tables.
      - Start every page with a line `--- page N ---`, where N is the page number starting at 1. Do this even for a single image or a one-page document.
      - Mark illegible parts as `[illegible]` in the text.

      Rules for `uncertain`: list every passage you read but are not sure about. Use an empty array when there are none.

      Rules for `language`: the ISO 639-1 code of the document's main language (e.g. "cs", "en").

      Rules for `data` (only when the schema asks for it): take values only from the document. A field that is not in the document or is illegible is null.
    PROMPT

    class InvalidInputError < StandardError; end
    class NotConfiguredError < StandardError; end
    class ModelError < StandardError; end

    # Parses the `schema` request param; a missing param stays nil, but a
    # parsed JSON `null` (or any non-object) is rejected.
    def self.parse_schema(json)
      return if json.nil?

      schema = JSON.parse(json)
      raise InvalidInputError, SCHEMA_ERROR unless object_schema?(schema)

      schema
    rescue JSON::ParserError
      raise InvalidInputError, 'schema is not valid JSON'
    end

    def self.object_schema?(schema)
      schema.is_a?(Hash) && schema['type'] == 'object'
    end

    def initialize(file_path, schema: nil, chat: nil)
      @file_path = file_path
      @schema = schema
      @chat = chat
    end

    def call
      media_type = detect_media_type
      validate_schema!
      response = request(media_type)

      result(response)
    end

    private

    def detect_media_type
      head = File.binread(@file_path, 8) || ''.b
      MEDIA_TYPES.each { |magic, type| return type if head.start_with?(magic) }

      raise InvalidInputError, 'unsupported file type, expected PDF, JPEG or PNG'
    end

    def validate_schema!
      return if @schema.nil?
      return if self.class.object_schema?(@schema)

      raise InvalidInputError, SCHEMA_ERROR
    end

    def chat
      @chat ||= begin
        api_key = ENV.fetch('ANTHROPIC_API_KEY', '')
        raise NotConfiguredError, 'ANTHROPIC_API_KEY is not configured' if api_key.empty?

        context = RubyLLM.context do |config|
          config.anthropic_api_key = api_key
          # Documents hold personal data: keep them out of logs and out of
          # Anthropic's file storage (RubyLLM uploads large files by default).
          config.logger = Logger.new(nil)
          config.auto_upload_large_files = false
        end
        context.chat(model: model, provider: :anthropic, assume_model_exists: true)
      end
    end

    def model
      model = ENV.fetch('ANTHROPIC_MODEL', '')
      model.empty? ? DEFAULT_MODEL : model
    end

    def request(media_type)
      chat.with_instructions(SYSTEM_PROMPT)
          .with_schema(output_schema)
          .with_max_output_tokens(MAX_TOKENS)
          .ask('Transcribe this document.', with: RubyLLM::Attachment.new(@file_path, mime_type: media_type))
    rescue RubyLLM::Error => e
      raise ModelError, "model request failed (#{e.class.name})"
    end

    def output_schema
      properties = {
        text: { type: 'string' },
        language: { type: 'string' },
        uncertain: { type: 'array', items: { type: 'string' } }
      }
      required = %w[text language uncertain]
      if @schema
        properties[:data] = @schema
        required << 'data'
      end

      { type: 'object', properties: properties, required: required, additionalProperties: false }
    end

    def result(response)
      raise ModelError, "model stopped with finish_reason #{response.finish_reason}" unless response.finish_reason == :stop

      output = parse(response)
      raise ModelError, 'model returned an incomplete result' unless valid_output?(output)

      output.slice('text', 'language', 'uncertain', *('data' if @schema))
    end

    def parse(response)
      response.parsed
    rescue JSON::ParserError
      raise ModelError, 'model returned invalid JSON'
    end

    def valid_output?(output)
      return false unless output.is_a?(Hash)
      return false unless output['text'].is_a?(String) && output['language'].is_a?(String)
      return false unless output['uncertain'].is_a?(Array) && output['uncertain'].all?(String)

      @schema.nil? || output['data'].is_a?(Hash)
    end
  end
end
