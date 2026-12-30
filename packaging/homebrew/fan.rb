# Copy this to Formula/fan.rb in the tap repository.
# Replace the sha256 with the checksum of the published v0.1.0 archive first.
class Fan < Formula
  desc "Terminal fan control with sensors, presets and timed runs"
  homepage "https://github.com/delowardev/mac-fan-control"
  url "https://github.com/delowardev/mac-fan-control/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  license "MIT"

  depends_on arch: :arm64
  depends_on macos: :ventura

  uses_from_macos "swift" => :build

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release", "--product", "fan"
    bin.install ".build/release/fan"
  end

  def caveats
    <<~EOS
      Changing fan speeds works only on Macs with an M1 Pro, and needs sudo.
      To give control back to macOS at any time:
        sudo fan auto
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/fan --version")
    assert_match "isn't a speed", shell_output("#{bin}/fan preset add test fast 2>&1", 1)
  end
end
