require "./spec_helper"

private def windows_tree : Hash(String, String)
  {
    "VS/VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt"             => "14.44.35207\n",
    "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/cl.exe"                    => "",
    "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/link.exe"                  => "",
    "Kits/10/Lib/10.0.22621.0/um/x64/kernel32.lib"                           => "",
    "Kits/10/Lib/10.0.26100.0/um/x64/kernel32.lib"                           => "",
    "Kits/10/Lib/10.0.99999.0/ucrt/x64/ucrt.lib"                             => "",
    "glfw/lib-vc2022/glfw3dll.lib"                                           => "",
    "glfw/lib-vc2022/glfw3.dll"                                              => "",
    "VulkanSDK/Lib/vulkan-1.lib"                                             => "",
    "VulkanSDK/Bin/glslangValidator.exe"                                     => "",
    "VS/VC/Redist/MSVC/14.44.35112/x64/Microsoft.VC143.CRT/vcruntime140.dll" => "",
    "vcpkg/lib/harfbuzz.lib"                                                 => "",
    "vcpkg/lib/fribidi.lib"                                                  => "",
    "vcpkg/lib/unibreak.lib"                                                 => "",
    "vcpkg/lib/tree-sitter.lib"                                              => "",
    "vcpkg/bin/harfbuzz.dll"                                                 => "",
    "vcpkg/bin/fribidi-0.dll"                                                => "",
  }
end

describe "Garnet::CLI::Doctor.windows_checks" do
  it "finds MSVC, the newest Windows SDK, GLFW and the Vulkan SDK" do
    with_tree(windows_tree) do |root|
      env = {"WindowsSdkDir" => File.join(root, "Kits", "10"), "VULKAN_SDK" => File.join(root, "VulkanSDK")}
      libraries = [File.join(root, "crystal"), File.join(root, "glfw", "lib-vc2022"), File.join(root, "vcpkg", "lib"), File.join(root, "vcpkg", "bin")]
      checks = Garnet::CLI::Doctor.windows_checks(env, File.join(root, "VS"), libraries)
      checks.map(&.name).should eq ["MSVC (vswhere)", "cl.exe", "link.exe", "Windows SDK", "Visual C++ runtime (redistributable DLLs)",
                                    "GLFW (glfw3dll.lib)", "glfw3.dll", "HarfBuzz (harfbuzz.lib)", "FriBidi (fribidi.lib)",
                                    "libunibreak (unibreak.lib)", "tree-sitter (tree-sitter.lib)", "SDL3 (SDL3.lib)", "Vulkan SDK", "glslangValidator"]
      checks.reject(&.ok).map(&.name).should eq ["SDL3 (SDL3.lib)"]
      checks.reject(&.ok).all?(&.required).should be_false
      checks[1].detail.should eq File.join(root, "VS", "VC", "Tools", "MSVC", "14.44.35207", "bin", "Hostx64", "x64", "cl.exe")
      checks[3].detail.should eq "10.0.26100.0 at #{File.join(root, "Kits", "10")}"
      checks[4].detail.should eq File.join(root, "VS", "VC", "Redist", "MSVC", "14.44.35112", "x64", "Microsoft.VC143.CRT")
      checks[5].detail.should eq File.join(root, "glfw", "lib-vc2022", "glfw3dll.lib")
      checks[8].detail.should eq "#{File.join(root, "vcpkg", "lib", "fribidi.lib")} (fribidi-0.dll)"
    end
  end

  it "fails the required checks without Visual Studio or GLFW" do
    with_tree({"empty/x" => ""}) do |root|
      env = {"WindowsSdkDir" => File.join(root, "Kits", "10")}
      checks = Garnet::CLI::Doctor.windows_checks(env, nil, [File.join(root, "empty")], vulkan: false)
      checks.select(&.required).reject(&.ok).map(&.name).should eq ["MSVC (vswhere)", "cl.exe", "link.exe", "Windows SDK", "GLFW (glfw3dll.lib)", "glfw3.dll"]
      checks.map(&.name).should_not contain "Vulkan SDK"
    end
  end

  it "warns about vcpkg libraries whose import library or DLL is missing, with the vcpkg command" do
    with_tree({"vcpkg/lib/harfbuzz.lib" => "", "vcpkg/lib/unibreak.lib" => ""}) do |root|
      checks = Garnet::CLI::Doctor.windows_checks({} of String => String, nil, [File.join(root, "vcpkg", "lib")], vulkan: false)
      harfbuzz = checks.find!(&.name.==("HarfBuzz (harfbuzz.lib)"))
      harfbuzz.ok.should be_false
      harfbuzz.detail.should eq "#{File.join(root, "vcpkg", "lib", "harfbuzz.lib")}, but no harfbuzz.dll on PATH"
      harfbuzz.hint.to_s.should contain Garnet::CLI::Doctor::VCPKG_INSTALL
      checks.find!(&.name.==("libunibreak (unibreak.lib)")).ok.should be_true
      checks.find!(&.name.==("FriBidi (fribidi.lib)")).detail.should eq "not in CRYSTAL_LIBRARY_PATH"
      checks.find!(&.name.==("tree-sitter (tree-sitter.lib)")).required.should be_false
    end
  end

  it "uses the newest MSVC toolset when Visual Studio records no default" do
    with_tree({"VS/VC/Tools/MSVC/14.29.30133/bin/Hostx64/x64/cl.exe"   => "",
               "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/cl.exe"   => "",
               "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/link.exe" => ""}) do |root|
      cl, link = Garnet::CLI::Doctor.msvc_tools(File.join(root, "VS"))
      cl.should eq File.join(root, "VS", "VC", "Tools", "MSVC", "14.44.35207", "bin", "Hostx64", "x64", "cl.exe")
      link.should_not be_nil
    end
  end
end
