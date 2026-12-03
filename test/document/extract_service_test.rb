# frozen_string_literal: true

require 'minitest/autorun'
require 'tempfile'

require_relative '../../services/document/extract_service'

module Document
  class ExtractServiceTest < Minitest::Test
    PDF_PATH = File.expand_path('../fixtures/two_page_template.pdf', __dir__)
    PNG_BYTES = "\x89PNG\r\n\x1A\n".b + ("\x00".b * 16)

    Message = Struct.new(:stop_reason, :content)
    Block = Struct.new(:type, :name, :input)

    # Stands in for Anthropic::Client: records every request and returns a
    # canned message (or raises a canned error).
    class FakeClient
      attr_reader :requests

      def initialize(response)
        @response = response
        @requests = []
      end

      def messages = self

      def create(params)
        @requests << params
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
      client = FakeClient.new(tool_message(text: "--- page 1 ---\nHello", language: 'en', uncertain: []))

      result = ExtractService.new(file(PNG_BYTES, 'scan.png'), client: client).call

      assert_equal({ 'text' => "--- page 1 ---\nHello", 'language' => 'en', 'uncertain' => [] }, result)
      request = client.requests.fetch(0)
      block = request[:messages][0][:content][0]
      assert_equal 'image', block[:type]
      assert_equal 'image/png', block[:source][:media_type]
      assert_equal expected_model, request[:model]
      tool = request[:tools].fetch(0)
      assert_equal({ type: 'tool', name: tool[:name] }, request[:tool_choice])
      refute tool[:input_schema][:properties].key?(:data)
      refute_includes tool[:input_schema][:required], 'data'
    end

    def test_pdf_with_schema_returns_data
      schema = { 'type' => 'object', 'properties' => { 'total' => { 'type' => %w[number null] } } }
      client = FakeClient.new(tool_message(text: '--- page 1 ---', language: 'cs', uncertain: ['x'], data: { total: nil }))

      result = ExtractService.new(PDF_PATH, schema: schema, client: client).call

      assert_equal({ 'total' => nil }, result['data'])
      assert_equal ['x'], result['uncertain']
      request = client.requests.fetch(0)
      block = request[:messages][0][:content][0]
      assert_equal 'document', block[:type]
      assert_equal 'application/pdf', block[:source][:media_type]
      input_schema = request[:tools][0][:input_schema]
      assert_same schema, input_schema[:properties][:data]
      assert_includes input_schema[:required], 'data'
    end

    def test_model_from_env
      with_env('ANTHROPIC_MODEL' => 'claude-test-model') do
        client = FakeClient.new(tool_message(text: '', language: 'en', uncertain: []))
        ExtractService.new(file(PNG_BYTES, 'a.png'), client: client).call

        assert_equal 'claude-test-model', client.requests[0][:model]
      end
    end

    def test_unsupported_file_type_is_rejected_without_calling_model
      client = FakeClient.new(tool_message(text: '', language: 'en', uncertain: []))

      error = assert_raises(ExtractService::InvalidInputError) do
        ExtractService.new(file('just some text', 'scan.pdf'), client: client).call
      end
      assert_match(/unsupported file type/, error.message)
      assert_empty client.requests
    end

    def test_invalid_or_non_object_schema_json_is_rejected
      ['{not json', '[]', 'null', '{"type":"array"}'].each do |json|
        assert_raises(ExtractService::InvalidInputError) { ExtractService.parse_schema(json) }
      end
      assert_nil ExtractService.parse_schema(nil)
    end

    def test_non_object_schema_is_rejected_without_calling_model
      client = FakeClient.new(tool_message(text: '', language: 'en', uncertain: []))

      [[], { 'type' => 'array' }].each do |schema|
        assert_raises(ExtractService::InvalidInputError) do
          ExtractService.new(PDF_PATH, schema: schema, client: client).call
        end
      end
      assert_empty client.requests
    end

    def test_missing_api_key_raises_not_configured
      with_env('ANTHROPIC_API_KEY' => nil) do
        error = assert_raises(ExtractService::NotConfiguredError) { ExtractService.new(PDF_PATH).call }
        assert_match(/ANTHROPIC_API_KEY/, error.message)
      end
    end

    def test_api_error_becomes_model_error
      [Anthropic::Errors::APITimeoutError.new(url: nil, request: nil),
       Anthropic::Errors::APIConnectionError.new(url: nil, request: nil)].each do |api_error|
        client = FakeClient.new(api_error)

        assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, client: client).call }
      end
    end

    def test_refusal_and_max_tokens_become_model_error
      %i[refusal max_tokens].each do |stop_reason|
        client = FakeClient.new(Message.new(stop_reason, []))

        error = assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, client: client).call }
        assert_match(/#{stop_reason}/, error.message)
      end
    end

    def test_incomplete_tool_input_becomes_model_error
      [{ language: 'en', uncertain: [] }, { text: 'a', language: 'en', uncertain: 'no' }].each do |input|
        client = FakeClient.new(tool_message(**input))

        assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, client: client).call }
      end
    end

    def test_missing_data_with_schema_becomes_model_error
      client = FakeClient.new(tool_message(text: 'a', language: 'en', uncertain: []))

      assert_raises(ExtractService::ModelError) do
        ExtractService.new(PDF_PATH, schema: { 'type' => 'object' }, client: client).call
      end
    end

    def test_missing_tool_use_block_becomes_model_error
      client = FakeClient.new(Message.new(:tool_use, [Block.new(:text, nil, nil)]))

      assert_raises(ExtractService::ModelError) { ExtractService.new(PDF_PATH, client: client).call }
    end

    private

    def tool_message(**input)
      Message.new(:tool_use, [Block.new(:tool_use, ExtractService::TOOL_NAME, input)])
    end

    def file(content, name)
      tempfile = Tempfile.new(name)
      tempfile.binmode
      tempfile.write(content)
      tempfile.flush
      @files << tempfile
      tempfile.path
    end

    def expected_model
      model = ENV.fetch('ANTHROPIC_MODEL', '')
      model.empty? ? 'claude-haiku-5-5' : model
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
