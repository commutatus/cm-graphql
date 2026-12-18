# frozen_string_literal: true

require 'active_record'
require 'active_support/all'
require 'base64'
require 'marcel'
require 'tmpdir'
require_relative '../app/models/concerns/attachable'

RSpec.describe Attachable do
  let(:root) { Dir.mktmpdir.tap { |dir| Dir.mkdir("#{dir}/tmp") } }
  let(:attached) { [] }
  let(:saved) { [] }
  let(:model) do
    files = attached
    saves = saved
    Class.new do
      include ActiveModel::Validations
      prepend(Module.new { def initialize; end })
      include Attachable

      def self.name = 'Document'
      def self.attachment_types = %i[scan photo]
      def transaction = yield

      attr_accessor :scan_file, :photo_file, :title

      def assign_attributes(attributes) = attributes.each { |name, value| send(:"#{name}=", value) }

      define_method(:save!) { saves << title }

      %i[scan photo].each do |attachment_type|
        define_method(attachment_type) do
          Object.new.tap do |attachment|
            attachment.define_singleton_method(:attach) do |io:, filename:, content_type:|
              files << { data: io.read, filename: filename, content_type: content_type }
            end
          end
        end
      end
    end
  end
  let(:record) { model.new }

  before { stub_const('Rails', double(root: root)) }
  after { FileUtils.remove_entry(root) }

  def upload(filename, data = 'hello', type: 'text/plain')
    { filename: filename, content: "data:#{type};base64,#{Base64.strict_encode64(data)}" }
  end

  it 'leaves files outside tmp alone when the filename walks up the directories' do
    File.write("#{root}/database.yml", 'original')
    record.scan_file = upload('../database.yml')

    record.save_attachment

    expect(File.exist?("#{root}/database.yml") && File.read("#{root}/database.yml")).to eq('original')
    expect(attached).to eq([{ data: 'hello', filename: 'database.yml', content_type: 'text/plain' }])
  end

  it 'attaches every file of a list' do
    record.scan_file = [upload('a.txt', 'first'), upload('b.txt', 'second')]

    record.save_attachment

    expect(attached.map { |file| file[:data] }).to eq(%w[first second])
  end

  it 'reports invalid content as a validation error and attaches nothing' do
    record.scan_file = [upload('a.txt'), { filename: 'b.txt', content: 'not a data uri' }]

    expect { record.save_attachment }.to raise_error(ActiveRecord::RecordInvalid)
    expect(record.errors.full_messages).to eq(['Scan is not a valid file'])
    expect(attached).to be_empty
  end

  it 'rejects a file over the size limit' do
    model.define_singleton_method(:attachment_max_size) { 4 }
    record.scan_file = upload('a.txt', 'hello')

    expect { record.save_attachment }.to raise_error(ActiveRecord::RecordInvalid)
    expect(record.errors.full_messages).to eq(['Scan is too large'])
  end

  it 'defaults the size limit to 1 GB and uses one set in a parent class' do
    expect(model.attachment_max_size).to eq(1.gigabyte)

    parent = Class.new { def self.attachment_max_size = 4 }
    child = Class.new(parent) { include Attachable }
    expect(child.attachment_max_size).to eq(4)
  end

  it 'rejects an oversized upload before decoding it' do
    model.define_singleton_method(:attachment_max_size) { 4 }
    record.scan_file = upload('a.txt', 'a' * 100)

    expect(Base64).not_to receive(:decode64)
    expect { record.save_attachment }.to raise_error(ActiveRecord::RecordInvalid)
    expect(record.errors.full_messages).to eq(['Scan is too large'])
  end

  it 'neither saves nor attaches anything when an upload of another attachment is rejected' do
    record.scan_file = upload('a.txt')
    record.photo_file = { filename: 'b.png', content: 'bad' }

    expect { record.save_with_attachments }.to raise_error(ActiveRecord::RecordInvalid)
    expect([saved, attached]).to eq([[], []])
  end

  it 'saves and then attaches every upload' do
    record.scan_file = upload('a.txt')

    record.save_with_attachments

    expect([saved.size, attached.size]).to eq([1, 1])
  end

  it 'does not save new attributes when an update has a rejected upload' do
    expect { record.update!(title: 'new', scan_file: { filename: 'a.txt', content: 'bad' }) }
      .to raise_error(ActiveRecord::RecordInvalid)
    expect([saved, attached]).to eq([[], []])

    expect(record.update!(title: 'new', scan_file: upload('a.txt'))).to be(true)
    expect([saved, attached.size]).to eq([['new'], 1])
  end

  it 'checks the real type of a file against the allowed types' do
    model.define_singleton_method(:attachment_content_types) { |_attachment_type| %w[image/png] }
    record.scan_file = upload('a.png', '%PDF-1.4', type: 'image/png')

    expect { record.save_attachment }.to raise_error(ActiveRecord::RecordInvalid)
    expect(record.errors.full_messages).to eq(['Scan has a file type that is not allowed'])
  end
end
