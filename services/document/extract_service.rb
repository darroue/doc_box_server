# frozen_string_literal: true

require 'anthropic'
require 'base64'
require 'json'

module Document
  # Sends a PDF/JPEG/PNG straight to Claude (vision) and returns a faithful
  # transcription, plus structured `data` shaped by the caller's JSON schema.
  # The structured output comes from a forced tool call whose input_schema
  # embeds that schema under `data`.
  class ExtractService
    DEFAULT_MODEL = 'claude-haiku-5-5'
    MAX_TOKENS = 16_000
    TOOL_NAME = 'record_extraction'
    SCHEMA_ERROR = 'schema must be a JSON Schema object with "type": "object"'

    MEDIA_TYPES = {
      '%PDF-'.b => 'application/pdf',
      "\xFF\xD8\xFF".b => 'image/jpeg',
      "\x89PNG\r\n\x1A\n".b => 'image/png'
    }.freeze

    SYSTEM_PROMPT = <<~PROMPT
      You transcribe documents. Record the result with the #{TOOL_NAME} tool.

      Rules for `text`:
      - Transcribe every page completely and faithfully, word for word. Do not summarize, do not classify the document type, do not add or guess content that is not in the document.
      - Write tables as Markdown tables.
      - Start every page with a line `--- page N ---`, where N is the page number starting at 1. Do this even for a single image or a one-page document.
      - Mark illegible parts as `[illegible]` in the text.

      Rules for `uncertain`: list every passage you read but are not sure about. Use an empty array when there are none.

      Rules for `language`: the ISO 639-1 code of the document's main language (e.g. "cs", "en").

      Rules for `data` (only when the tool asks for it): take values only from the document. A field that is not in the document or is illegible is null.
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

    def initialize(file_path, schema: nil, client: nil)
      @file_path = file_path
      @schema = schema
      @client = client
    end

    def call
      media_type = detect_media_type
      validate_schema!
      message = request(media_type)

      tool_input(message)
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

    def client
      @client ||= begin
        api_key = ENV.fetch('ANTHROPIC_API_KEY', '')
        raise NotConfiguredError, 'ANTHROPIC_API_KEY is not configured' if api_key.empty?

        Anthropic::Client.new(api_key: api_key)
      end
    end

    def model
      model = ENV.fetch('ANTHROPIC_MODEL', '')
      model.empty? ? DEFAULT_MODEL : model
    end

    def request(media_type)
      client.messages.create(
        model: model,
        max_tokens: MAX_TOKENS,
        system: SYSTEM_PROMPT,
        messages: [{ role: 'user', content: [file_block(media_type), { type: 'text', text: 'Transcribe this document.' }] }],
        tools: [{ name: TOOL_NAME, description: 'Records the transcription of the document.', input_schema: input_schema }],
        tool_choice: { type: 'tool', name: TOOL_NAME }
      )
    rescue Anthropic::Errors::APIError => e
      raise ModelError, "model request failed (#{e.class.name})"
    end

    def file_block(media_type)
      {
        type: media_type == 'application/pdf' ? 'document' : 'image',
        source: { type: 'base64', media_type: media_type, data: Base64.strict_encode64(File.binread(@file_path)) }
      }
    end

    def input_schema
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

      { type: 'object', properties: properties, required: required }
    end

    def tool_input(message)
      raise ModelError, "model stopped with stop_reason #{message.stop_reason}" unless message.stop_reason.to_s == 'tool_use'

      block = message.content.find { |b| b.type.to_s == 'tool_use' && b.name == TOOL_NAME }
      raise ModelError, 'model returned no tool_use block' unless block

      # The SDK hands input over with symbol keys; normalize to string keys.
      input = JSON.parse(JSON.generate(block.input))
      raise ModelError, 'model returned an incomplete result' unless valid_input?(input)

      input.slice('text', 'language', 'uncertain', *('data' if @schema))
    end

    def valid_input?(input)
      return false unless input.is_a?(Hash)
      return false unless input['text'].is_a?(String) && input['language'].is_a?(String)
      return false unless input['uncertain'].is_a?(Array) && input['uncertain'].all?(String)

      @schema.nil? || input['data'].is_a?(Hash)
    end
  end
end
