# Third-Party Notices

FlekDeck includes software developed by third parties. Each component
remains subject to its respective copyright and license terms.

## LiveContainer

Project: https://github.com/LiveContainer/LiveContainer  
License: [GNU Affero General Public License v3.0](./LICENSE)

FlekDeck is a modified version of LiveContainer.

Existing copyright, authorship, and license notices from the original
LiveContainer source code have been retained.

## Dragula

Project: https://github.com/mufasaYC/Dragula  
Author: Mustafa Yusuf  
License: MIT License

### MIT License

Copyright (c) 2025 Mustafa Yusuf

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the “Software”),
to deal in the Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included
in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS
OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR
OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

## StikJIT

Project: https://github.com/StikDebug/StikJIT  
License: [Mozilla Public License 2.0](https://github.com/StikDebug/StikJIT/blob/main/LICENSE)

FlekDeck includes StikJIT as a compiled framework, unmodified, to enable
JIT for the apps it runs. Its source code is available at the project
address above. StikJIT is brought in through the LiveContainer project,
together with the code that runs it.

The JIT scripts inside the framework, `universal.js` and `legacy.js`,
come from [StikDebug](https://github.com/StikDebug/StikDebug) and are
licensed under the
[GNU Affero General Public License v3.0](https://github.com/StikDebug/StikDebug/blob/main/LICENSE).

## idevice

Project: https://github.com/jkcoxson/idevice  
Author: Jackson Coxson  
License: MIT License

idevice is compiled into StikJIT, and its pairing functions into
`IdevicePairing.dylib`, with which FlekDeck creates a pairing file on the
device. `IdevicePairing/build.sh` builds that library from the copy of
idevice in the StikJIT repository.

### MIT License

Copyright 2026 Jackson Coxson

Permission is hereby granted, free of charge, to any person obtaining a
copy of this software and associated documentation files (the “Software”),
to deal in the Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included
in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS
OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR
OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

## LocalDevVPN

Project: https://github.com/jkcoxson/LocalDevVPN (formerly
[StosVPN](https://github.com/SideStore/StosVPN))  
Authors: SideStore Team

The VPN FlekDeck provides for built-in JIT is based on the approach of
LocalDevVPN: a packet tunnel that hands every packet straight back with
its source and destination addresses exchanged. FlekDeck's tunnel was
written for FlekDeck and includes no LocalDevVPN code; it keeps
LocalDevVPN's addresses so that either VPN works with the same tools.

## Geode

Project: https://github.com/geode-sdk/ios-launcher  
Authors: Geode team  
License: Boost Software License 1.0

FlekDeck includes `TuliphookJIT.js`, the JIT script from Geode's iOS
launcher, unchanged (in `FlekGeodeJITScript.swift`, with its licence).
`FlekGeodePatcher.c`, which prepares the game for Geode without JIT, follows
the launcher's `Patcher.mm` and carries over, rewritten in C, the ARM64 code
generator of [TulipHook](https://github.com/geode-sdk/TulipHook) (Geode
team, Boost Software License 1.0); the licence is in the file.
FlekDeck can also run [Geode](https://github.com/geode-sdk/geode), the mod
loader for Geometry Dash, for a copy of the game the user installs; the
loader and its resources are downloaded from Geode's servers on the device
and are not part of FlekDeck.

### Boost Software License 1.0

Boost Software License - Version 1.0 - August 17th, 2003

Permission is hereby granted, free of charge, to any person or organization
obtaining a copy of the software and accompanying documentation covered by
this license (the "Software") to use, reproduce, display, distribute,
execute, and transmit the Software, and to prepare derivative works of the
Software, and to permit third-parties to whom the Software is furnished to
do so, all subject to the following:

The copyright notices in the Software and this entire statement, including
the above license grant, this restriction and the following disclaimer,
must be included in all copies of the Software, in whole or in part, and
all derivative works of the Software, unless such copies or derivative
works are solely in the form of machine-executable object code generated by
a source language processor.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE, TITLE AND NON-INFRINGEMENT. IN NO EVENT
SHALL THE COPYRIGHT HOLDERS OR ANYONE DISTRIBUTING THE SOFTWARE BE LIABLE
FOR ANY DAMAGES OR OTHER LIABILITY, WHETHER IN CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.

## Zstandard

Project: https://github.com/meta/zstd  
Authors: Meta Platforms, Inc. and affiliates  
License: BSD 3-Clause (zstd is offered under BSD or GPLv2; FlekDeck uses the BSD licence)

FlekDeck includes the decompressor of zstd 1.5.7, combined into one file
(`zstddeclib.h`) the way zstd builds its own single-file decoder and
otherwise unchanged, to unpack Geode mods compressed with zstd.

### BSD License

For Zstandard software

Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

 * Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

 * Neither the name Facebook, nor Meta, nor the names of its contributors may
   be used to endorse or promote products derived from this software without
   specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
