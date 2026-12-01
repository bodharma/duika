# Protocol sources

The encryption implementation is a Swift port of
[aioairctrl](https://github.com/kongo09/aioairctrl), version 0.3.1.
CoAP status/control/sync messages follow that library's protocol.

MIT License

Copyright (c) 2020 betaboon, 2026 kongo09

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

Device field mappings were ported from the published protocol tables in
[Philips Heater CoAP](https://github.com/mrverrall/philips-heater-coap/blob/main/DEVICE_MAPPING.md),
including CX3120 oscillation (45), medium heat (67), current temperature in
tenths of a degree, target temperature in whole degrees, and native timer
selection/remaining-minute fields. Timer codes also follow the published
[upstream timer mappings](https://github.com/kongo09/philips-airpurifier-coap/blob/964ef214fc7de1aa6d98f9e392b7c404426f6ee5/custom_components/philips_airpurifier_coap/const.py).
Auto+ remains outside this version's scope.

Those mappings are also distributed under the MIT License above, with this
additional copyright notice: Copyright (c) 2026 Verrall.
