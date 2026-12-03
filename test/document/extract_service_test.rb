# frozen_string_literal: true

require 'minitest/autorun'
require 'tempfile'

require_relative '../../services/document/extract_service'

module Document
  class ExtractServiceTest < Minitest::Test
    PDF_PATH = File.expand_path('../fixtures/two_page_template.pdf', __dir__)
    PNG_BYTES = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 16)

    Response = Struct.new(:finish_reason, :content) do
      def parsed = JSON.parse(content)
    end

    # Stands in for RubyLLM::Chat: records what the service configures and
    # asks, and returns a canned response (or raises a canned error).
    class FakeChat
      attr_reader :instructions, :schema, :max_tokens, :asks

      def initialize(response)
        @response = response
        @asks = []
      end

      def with_instructions(instructions)
        @instructions = instructions
        self
      end

      def with_schema(schema)
        @schema = schema
        self
      end

      def with_max_output_tokens(max_tokens)
        @max_tokens = max_tokens
        self
      end

      def ask(message, with:)
        @asks << { message: message, attachment: with }
        raise @response if @response.is_a?(Exception)

        @response
      end
    end

    def setup
      @files = []
    end

    def teardown
      @files.each(&:close!)
    end

    def test_png_without_schema
      chat = FakeChat.new(json_response(text: "--- page 1 ---\nHello", language: 'en', uncertain: []))

      result = ExtractService.new(file(PNG_BYTES, 'scan.png'), chat: chat).call

      assert_equal({ 'text' => "--- page 1 ---\nHello", 'language' => 'en', 'uncertain' => [] }, result)
      attachment = chat.asks.fetch(0)[:attachment]
      assert_predicate attachment, :image?
      assert_equal 'image/png', attachment.mime_type
      assert_equal ExtractService::SYSTEM_PROMPT, chat.instructions
      assert_equal ExtractService::MAX_TOKENS, chat.max_tokens
      refute chat.schema[:properties].key?(:data)
      refute_includes chat.schema[:required], 'data'
    end

    def test_pdf_with_schema_returns_data
      schema = { 'type' => 'object', 'properties' => { 'total' => { 'type' => %w[number null] } } }
      chat = FakeChat.new(json_response(text: '--- page 1 ---', language: 'cs', uncertain: ['x'], data: { total: nil }))

      result = ExtractService.new(PDF_PATH, schema: schema, chat: chat).call

      assert_equal({ 'total' => nil }, result['data'])
      assert_equal ['x'], result['uncertain']
      attachment = chat.asks.fetch(0)[:attachment]
      assert_predicate attachment, :pdf?
      assert_equal 'application/pdf', attachment.mime_type
      assert_same schema, chat.schema[:properties][:data]
      assert_includes chat.schema[:required], 'data'
    end

    def test_default_chat_uses_model_from_env_or_default
      with_env('ANTHROPIC_API_KEY' => 'test-key', 'ANTHROPIC_MODEL' => nil) do
        assert_equal 'claude-haiku-5-5', default_chat.model.id
      end
      with_env('ANTHROPIC_API_KEY' => 'test-key', 'ANTHROPIC_MODEL' => 'claude-test-model') do
        chat = default_chat
        assert_equal 'claude-test-model', chat.model.id
        assert_equal :anthropic, chat.model.provider.to_sym
      end
    end

    def test_unsupported_file_type_is_rejected_without_calling_model
      chat = FakeChat.new(json_response(text: '', language: 'en', uncertain: []))

      error = assert_raises(ExtractService::InvalidInputError) do
        ExtractService.new(file('just some text', 'scan.pdf'), chat: chat).call
      end
      assert_match(/unsupported file type/, error.message)
      assert_empty chat.asks
    end

    def test_invalid_or_non_object_schema_json_is_rejected
      ['{not json', '[]', 'null', '{"type":"array"}'].each do |json|
        assert_raises(ExtractService::InvalidInputError) { ExtractService.parse_schema(json) }
      end
      assert_nil ExtractService.parse_schema(nil)
    end

    def test_non_object_schema_is_rejected_without_calling_model
      chat = FakeChat.new(json_response(text: '', language: 'en', uncertain: []))

      [[], { 'type' => 'array' }].each do |schema|
        assert_raises(ExtractService::InvalidInputError) do
          ExtractService.new(PDF_PATH, schema: schema, chat: chat).call
        end
      end
      assert_empty chat.asks
    end

    def test_missing_api_key_raises_not_configured
      with_env('ANTHROPIC_API_KEY' => nil) do
        error = assert_raises(ExtractService::NotConfiguredError) { ExtractService.new(PDF_PATH).call }
        assert_match(/ANTHROPIC_API_KEY/, error.message)
      end
    end

    def test_ruby_llm_error_becomes_model_error
      [RubyLLM::ConnectionError.new('timed out'), RubyLLM::RateLimitError.new('slow down')].each do |llm_error|
        chat = FakeChat.new(llm_error)

        error = assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, chat: chat).call }
        refute_match(/timed out|slow down/, error.message)
      end
    end

    def test_refusal_and_max_tokens_become_model_error
      %i[content_filter max_tokens].each do |finish_reason|
        chat = FakeChat.new(Response.new(finish_reason, '{}'))

        error = assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, chat: chat).call }
        assert_match(/#{finish_reason}/, error.message)
      end
    end

    def test_incomplete_or_invalid_output_becomes_model_error
      ['{"language":"en","uncertain":[]}', '{"text":"a","language":"en","uncertain":"no"}', 'not json', '[]']
        .each do |content|
        chat = FakeChat.new(Response.new(:stop, content))

        assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, chat: chat).call }
      end
    end

    def test_missing_data_with_schema_becomes_model_error
      chat = FakeChat.new(json_response(text: 'a', language: 'en', uncertain: []))

      assert_raises(ExtractService::ModelError) do
        ExtractService.new(PDF_PATH, schema: { 'type' => 'object' }, chat: chat).call
      end
    end

    private

    def json_response(**output)
      Response.new(:stop, JSON.generate(output))
    end

    def default_chat
      ExtractService.new(PDF_PATH).send(:chat)
    end

    def file(content, name)
      tempfile = Tempfile.new(name)
      tempfile.binmode
      tempfile.write(content)
      tempfile.flush
      @files << tempfile
      tempfile.path
    end

    def with_env(vars)
      saved = vars.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
      vars.each { |k, v| ENV[k] = v }
      yield
    ensure
      saved.each { |k, v| ENV[k] = v }
    end
  end
end
