# frozen_string_literal: true

require 'tmpdir'

# rubocop:disable Metrics/BlockLength
describe WinRM::FS::FileManager do
  subject(:file_manager) { described_class.new(connection) }

  let(:connection) { instance_double(WinRM::Connection, logger: Logger.new(IO::NULL)) }
  let(:shell) { double('PowerShell shell', close: nil) }
  let(:next_shell) { double('second PowerShell shell', close: nil) }
  let(:source) { "\xFFabcdefghijk\x00".b }
  let(:remote_path) { 'C:/src.bin' }
  let(:chunk_size) { 4 }

  around do |example|
    Dir.mktmpdir do |dir|
      @destination = File.join(dir, 'out.bin')
      example.run
    end
  end

  context 'with a successful transfer' do
    it 'downloads every chunk through EOF in one shell and preserves a trailing NUL' do
      shells = [shell, next_shell]
      stub_shells(shells)
      expect_file_reads(shell, remote_path, source)
      expect_file_reads(next_shell, remote_path, source)

      expect(file_manager.download(remote_path, @destination, chunk_size)).to eq true
      expect(File.binread(@destination)).to eq source
      expect(connection).to have_received(:shell).with(:powershell).once
      expect(shell).to have_received(:close).once

      expect(file_manager.download(remote_path, @destination, chunk_size)).to eq true
      expect(next_shell).to have_received(:close).once
      expect(shells).to be_empty
    end

    it 'uses the same shell for directory listings and nested file reads' do
      stub_shells([shell])
      expect_directory(shell, 'C:/root', %w[src.bin nested])
      expect_file_reads(shell, 'C:/root/src.bin', source)
      expect_directory(shell, 'C:/root/nested', ['child.bin'])
      expect_file_reads(shell, 'C:/root/nested/child.bin', source)

      result = file_manager.download('C:/root', @destination, chunk_size)

      expect(result).to eq %w[src.bin nested]
      expect(File.binread(File.join(@destination, 'root', 'src.bin'))).to eq source
      expect(File.binread(File.join(@destination, 'root', 'nested', 'child.bin'))).to eq source
      expect(connection).to have_received(:shell).with(:powershell).once
      expect(shell).to have_received(:close).once
    end

    it 'uses a separate shell for an exists? call while a download is active' do
      stub_shells([shell, next_shell])
      expect(next_shell).to receive(:run).and_return(output(0))
      expect(shell).to receive(:run).with(read_command(remote_path, 0)).ordered do
        expect(Thread.new { file_manager.exists?(remote_path) }.value).to eq true
        chunk_output(source, 0)
      end
      expect_file_reads(shell, remote_path, source, start: chunk_size)

      expect(file_manager.download(remote_path, @destination, chunk_size)).to eq true
      expect(File.binread(@destination)).to eq source
      expect(shell).to have_received(:close).once
      expect(next_shell).to have_received(:close).once
    end
  end

  context 'with a failed transfer' do
    before do
      stub_shells([shell, next_shell])
      expect(shell).to receive(:run).with(read_command(remote_path, 0)).ordered.and_return(chunk_output(source, 0))
    end

    it 'closes the shell after an early false return and opens a fresh one on retry' do
      expect(shell).to receive(:run).with(read_command(remote_path, chunk_size)).ordered.and_return(output(1))

      expect(file_manager.download(remote_path, @destination, chunk_size)).to eq false
      expect_retry_to_succeed
    end

    it 'closes the shell after an exception and opens a fresh one on retry' do
      expect(shell).to receive(:run).with(read_command(remote_path, chunk_size))
                                    .ordered.and_raise(WinRM::WinRMError, 'read failed')

      expect { file_manager.download(remote_path, @destination, chunk_size) }
        .to raise_error(WinRM::WinRMError, 'read failed')
      expect_retry_to_succeed
    end
  end

  def stub_shells(shells)
    allow(connection).to receive(:shell).with(:powershell) do |*_, &block|
      opened_shell = shells.shift || raise('Unexpected PowerShell shell request')
      next opened_shell unless block

      begin
        block.call(opened_shell)
      ensure
        opened_shell.close
      end
    end
  end

  def output(exitcode, stdout = '')
    result = WinRM::Output.new
    result << { stdout: stdout }
    result.exitcode = exitcode
    result
  end

  def read_command(path, offset)
    a_string_matching(/"#{Regexp.escape(path)}"[^\n]*\n\$index = #{offset}\r?\n\$chunkSize = #{chunk_size}\r?\n/)
  end

  def chunk_output(contents, offset)
    chunk = contents.byteslice(offset, chunk_size).to_s
    # PowerShell's inclusive slice includes a zero-filled byte on short reads, including EOF.
    chunk += "\x00" if chunk.bytesize < chunk_size
    output(0, Base64.strict_encode64(chunk))
  end

  def expect_file_reads(active_shell, path, contents, start: 0)
    offsets = (start...contents.bytesize).step(chunk_size).to_a << contents.bytesize
    offsets.each do |offset|
      expect(active_shell).to receive(:run).with(read_command(path, offset))
                                           .ordered.and_return(chunk_output(contents, offset))
    end
  end

  def expect_directory(active_shell, path, children)
    expect(active_shell).to receive(:run).with(read_command(path, 0)).ordered.and_return(output(2))
    expect(active_shell).to receive(:run).with("Get-ChildItem #{path} | Select-Object Name")
                                         .ordered.and_return(output(0, (['Name', '----'] + children).join("\n")))
  end

  def expect_retry_to_succeed
    expect_file_reads(next_shell, remote_path, source)
    expect(shell).to have_received(:close).once
    expect(file_manager.download(remote_path, @destination, chunk_size)).to be true
    expect(next_shell).to have_received(:close).once
  end
end
# rubocop:enable Metrics/BlockLength
