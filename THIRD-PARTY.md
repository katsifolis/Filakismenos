# Third-party software

Filakismenos is GPL-2.0-or-later ([LICENSE](LICENSE)) and a fork of [PS4Recomp](https://github.com/wie-project/PS4Recomp), GPL-2.0-or-later. The app contains the parts below, as source, as a static library or compiled in. Their licence texts are in the app under `Contents/Resources/licenses`.

| Part | Used for | Licence | Text |
| :-- | :-- | :-- | :-- |
| [shadPS4](https://github.com/shadps4-emu/shadPS4) | Shader recompiler (`3rdparty/gcn-recompiler`), parts of the runtime | GPL-2.0-or-later | `LICENSE` |
| [SPIRV-Cross](https://github.com/wie-project/SPIRV-PS4Recomp-Cross), Khronos Group and contributors | SPIR-V to Metal | Apache-2.0 or MIT, used under MIT | `spirv-cross.txt` |
| [Sirit](https://github.com/shadps4-emu/sirit) | Writing SPIR-V | BSD-3-Clause | `sirit.txt` |
| [SPIRV-Headers](https://github.com/KhronosGroup/SPIRV-Headers) | SPIR-V definitions | MIT | `spirv-headers.txt` |
| [{fmt}](https://github.com/fmtlib/fmt) | Text formatting | MIT | `fmt.txt` |
| [magic_enum](https://github.com/Neargye/magic_enum) | Enum names | MIT | `magic_enum.txt` |
| [Boost](https://www.boost.org) (Container, Intrusive, Move, Config) | Containers | BSL-1.0 | `boost.txt` |
| [LibAtrac9](https://github.com/shadps4-emu/ext-LibAtrac9), Alex Barney | Sound decoder | MIT | `libatrac9.txt` |
| [minimp3](https://github.com/lieff/minimp3) | Sound decoder | CC0-1.0 | `minimp3.txt` |
| [D3D11 Fixed Function Tessellator Reference](https://github.com/microsoft/DirectX-Specs), Microsoft | Tessellation | MIT | `tessellator.txt` |
| [vgmstream](https://github.com/vgmstream/vgmstream) | Coefficients of the VAG decoder | ISC | `vgmstream.txt` |
| [Go](https://go.dev) runtime and standard library, [golang.org/x/arch](https://pkg.go.dev/golang.org/x/arch) | `ps4-recomp` | BSD-3-Clause | `go.txt`, `x-arch.txt` |

FreeType, FFmpeg and ninja are not included: they come from the player's own Homebrew installation. The build copies the libraries it links into the finished game, which stays on the player's Mac.
