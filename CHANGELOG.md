# Changelog

## [0.7.28](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.27...branchdam-mobile-v0.7.28) (2027-01-02)


### Bug Fixes

* **core:** clone http.DefaultTransport with timeouts, harden FetchServerThumbnail temp file, and check rerootedPath containment ([36dc020](https://github.com/s3ntin3l8/branchdam-mobile/commit/36dc020727b89a680e4ec2e593383fc62f12940f))
* **ios:** refresh the pending import card after saving a server asset ([ec5b2d5](https://github.com/s3ntin3l8/branchdam-mobile/commit/ec5b2d51a82d1716a91ff9c47fd3976c4a0a30df))

## [0.7.27](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.26...branchdam-mobile-v0.7.27) (2026-12-27)


### Features

* **android:** show the server's permanently failed event count from the handshake ([f01894e](https://github.com/s3ntin3l8/branchdam-mobile/commit/f01894e418bae596a4fc9db684b8b1ce9f361d67)), refs [#647](https://github.com/s3ntin3l8/branchdam-mobile/issues/647)
* **ios:** show the server's permanently failed event count from the handshake ([8314000](https://github.com/s3ntin3l8/branchdam-mobile/commit/83140001be307b99b2e7bbf3c95df4a14296e5b3)), refs [#648](https://github.com/s3ntin3l8/branchdam-mobile/issues/648)


### Bug Fixes

* **ios:** keep Server and Settings out of the iPhone More tab ([3dc9a45](https://github.com/s3ntin3l8/branchdam-mobile/commit/3dc9a4599133fcd47db7f0213b728cec3c2c33d7))

## [0.7.26](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.25...branchdam-mobile-v0.7.26) (2026-12-26)


### Features

* **android:** show photos waiting for an import decision inside the app ([08df929](https://github.com/s3ntin3l8/branchdam-mobile/commit/08df9296f93465c5f71ffd93a2018dce1435eb9a))
* **android:** show update-required banner and classify server error codes ([8563fd5](https://github.com/s3ntin3l8/branchdam-mobile/commit/8563fd5943d20735f13390c25baf6522f1964e14))
* **android:** support the device setting hide and review ([1c0557b](https://github.com/s3ntin3l8/branchdam-mobile/commit/1c0557b090eef7024754586fa938fd9e3d118cea))
* **core:** handle the ACCOUNT_DISABLED agent error code on Android and iOS ([faa1233](https://github.com/s3ntin3l8/branchdam-mobile/commit/faa1233ae92bddf7df95d7e484bb75f6956a8a9d))
* **core:** tell the server when a binned photo is restored ([e407079](https://github.com/s3ntin3l8/branchdam-mobile/commit/e4070799817999d96aa2f3582736ce77b0a63407))
* **ios:** ask about server trash for deleted photos and handle server removals ([b129f77](https://github.com/s3ntin3l8/branchdam-mobile/commit/b129f77837ff6f1cc82de11be8a9b807896bebca))
* **ios:** list photos waiting for an import decision in the app ([4cf7d60](https://github.com/s3ntin3l8/branchdam-mobile/commit/4cf7d60a50723d92dae8ab8d7a236e5aaa343258))
* **ios:** offer photos that become visible after access is widened ([35ac3d7](https://github.com/s3ntin3l8/branchdam-mobile/commit/35ac3d720f166be7de13cafc7126d2ba082b0748))
* **ios:** show an update-required banner when the app is below the server minimum ([ac567e0](https://github.com/s3ntin3l8/branchdam-mobile/commit/ac567e0d4c181677b751d31519837c5c23cdc3e2))
* **ios:** support hide and review, and report restored photos ([0318bda](https://github.com/s3ntin3l8/branchdam-mobile/commit/0318bdabfd5e695c9faa3913218bb3d92a258668))


### Bug Fixes

* **android:** check free space before staging a card, "Import now" or a gallery selection ([a8eba0b](https://github.com/s3ntin3l8/branchdam-mobile/commit/a8eba0ba59bfaa87e179ab318991bf43c116e8d4))
* **android:** don't advance the scan cursor while photo access is partial ([b211d04](https://github.com/s3ntin3l8/branchdam-mobile/commit/b211d04c3f91e2c38d28bbfe0e45fc3116b1025b))
* **android:** don't record a sync skipped by a leftover cancel flag as successful ([9d7735e](https://github.com/s3ntin3l8/branchdam-mobile/commit/9d7735e5041e396800e3c17993e321b7d1bd0bfa))
* **android:** exclude queue.db and the encrypted prefs from device-to-device transfer ([7c4aea6](https://github.com/s3ntin3l8/branchdam-mobile/commit/7c4aea66c8535e1855539371efeea03395d22708))
* **android:** include a motion photo's video in the Gallery backup status ([4d30588](https://github.com/s3ntin3l8/branchdam-mobile/commit/4d30588e9889406306d5527faa4141b719af1152))
* **android:** keep pending card imports when MediaStore is rebuilt ([49f8ee8](https://github.com/s3ntin3l8/branchdam-mobile/commit/49f8ee8538016d8ec5f91969f5313731ef7bfccc))
* **android:** keep scanning after an unrelated QR code ([debf5a9](https://github.com/s3ntin3l8/branchdam-mobile/commit/debf5a98a85fb944b74591125536bf9d463285f5)), refs [#607](https://github.com/s3ntin3l8/branchdam-mobile/issues/607)
* **android:** move card labels and the gallery load error to strings.xml ([29e916e](https://github.com/s3ntin3l8/branchdam-mobile/commit/29e916e52660d0cfb8137df7913892610d9b6e46))
* **android:** move the remaining user-facing text to strings.xml ([0705972](https://github.com/s3ntin3l8/branchdam-mobile/commit/0705972aeca1a86ea9a2ba9957dec960b86f90f0))
* **android:** record a delete before the system dialog, not after it ([9459506](https://github.com/s3ntin3l8/branchdam-mobile/commit/9459506801cac80e3250024c589c221f8a15754a))
* **android:** reset the per-collection scan cursors when MediaStore is rebuilt ([7ef1a60](https://github.com/s3ntin3l8/branchdam-mobile/commit/7ef1a60126bc455fdaf06e6e64105549401c283f))
* **android:** run the card import as foreground work and report an interrupted one ([0e75402](https://github.com/s3ntin3l8/branchdam-mobile/commit/0e75402572906b4b441844a566794cb1dd703380))
* **android:** show a RAW+JPEG pair as backed up only when both files are ([3e22fc5](https://github.com/s3ntin3l8/branchdam-mobile/commit/3e22fc58ed433e4110e7797f8f3cd1e5ac45ac3f))
* **android:** show failed uploads on the Sync screen ([9b417b7](https://github.com/s3ntin3l8/branchdam-mobile/commit/9b417b725fb030de184e5afbce97b60047b2121b))
* **android:** start a sync after a card import ([7c06469](https://github.com/s3ntin3l8/branchdam-mobile/commit/7c06469f61f3bbe31e846dee5c870d1523dd80b2))
* **android:** tell the user which card files are not imported ([ecb5e39](https://github.com/s3ntin3l8/branchdam-mobile/commit/ecb5e397cc129fd002fbefa1aa3e77c2a7bfca8c))
* **ci:** build a manually dispatched release from its tag ([8283700](https://github.com/s3ntin3l8/branchdam-mobile/commit/82837008008ccdd838f5bbd3ace9327b4c9cc274))
* **ci:** fail the ELF alignment check when it finds nothing to check ([#639](https://github.com/s3ntin3l8/branchdam-mobile/issues/639)) ([c05d61c](https://github.com/s3ntin3l8/branchdam-mobile/commit/c05d61cc0c84dffc48a2e035edc7793dea38971a)), refs [#627](https://github.com/s3ntin3l8/branchdam-mobile/issues/627)
* **ci:** give the release build jobs read-only tokens ([c3b0a4f](https://github.com/s3ntin3l8/branchdam-mobile/commit/c3b0a4f24006bf0c8f0ceb271ed960a4fe90c26b))
* **ci:** strip the tag prefix from the release version and asset names ([2f3e770](https://github.com/s3ntin3l8/branchdam-mobile/commit/2f3e7705a3f2c0f5f2c460af0afa40a9ac6e98e8))
* **core:** count a restored photo as using its server copy again ([12118ff](https://github.com/s3ntin3l8/branchdam-mobile/commit/12118ff5d90b2c1f6de997fe7bd7ed72daee27fc))
* **core:** do not trash the server copy while another phone item still uses it ([7dc95a3](https://github.com/s3ntin3l8/branchdam-mobile/commit/7dc95a3211188f0c5ee20ba1e41f339608218e83))
* **core:** don't let an unreachable server use up upload and event retries ([b45339b](https://github.com/s3ntin3l8/branchdam-mobile/commit/b45339bd45c828ff0bff51da39b8cc96bb626556))
* **core:** forget a server removal once the item is uploaded again ([5167c81](https://github.com/s3ntin3l8/branchdam-mobile/commit/5167c810d203a6f3d6978c5f92b74f7ae0ab5744)), refs [#600](https://github.com/s3ntin3l8/branchdam-mobile/issues/600)
* **core:** forget a server removal when the item is restored on the phone ([ffa0389](https://github.com/s3ntin3l8/branchdam-mobile/commit/ffa0389469d35837183b25ec0512d94610985e98))
* **core:** keep identical photos separate when a queued upload's content changes ([ae81dab](https://github.com/s3ntin3l8/branchdam-mobile/commit/ae81dabf804fcabc3440573b588ddbce9bfdf0b0))
* **core:** keep the upload row owner in step when its file path is repointed ([ac112e3](https://github.com/s3ntin3l8/branchdam-mobile/commit/ac112e3f1e77c6d21ab87fa2a838ccd8f9374d39))
* **core:** let cancel calls through while open or close is waiting ([faad791](https://github.com/s3ntin3l8/branchdam-mobile/commit/faad79131418e699cdcd33e38e489f83ed23b4ed))
* **core:** map a server removal to every phone copy of the photo ([2604cb6](https://github.com/s3ntin3l8/branchdam-mobile/commit/2604cb6fd9edbad1a89a1b09a4a240619bd63a3d))
* **core:** never take a photo's backup status from its filename ([1457f47](https://github.com/s3ntin3l8/branchdam-mobile/commit/1457f47392701d76ec1f733cc1e85267ed99b4a4))
* **core:** point a pending upload at the newly staged copy when the old one is gone ([0f19df6](https://github.com/s3ntin3l8/branchdam-mobile/commit/0f19df6e52f33c2e56aed1203b268a4a78b289bf))
* **core:** re-offer the library after pairing with a different server ([e8119a8](https://github.com/s3ntin3l8/branchdam-mobile/commit/e8119a8939d0c8bd35ab90c8b317b56b143607dc))
* **core:** sync the contract and pass through the PATH_RESERVED and PATH_CONFLICT codes ([a9e1bdf](https://github.com/s3ntin3l8/branchdam-mobile/commit/a9e1bdf16e9d329d6277ae75a4e105f75b3b9b2e))
* **core:** upload the files that fit when a batch exceeds the server's free space ([e4505a0](https://github.com/s3ntin3l8/branchdam-mobile/commit/e4505a0e228b9f1e1243d393a547ed8cd444e53b))
* **ios:** answer server removals that name only a companion file ([10e858d](https://github.com/s3ntin3l8/branchdam-mobile/commit/10e858db3485a1a270b126edeecca9dd7aca7b1b)), refs [#708](https://github.com/s3ntin3l8/branchdam-mobile/issues/708)
* **ios:** bound staging space and respect mobile data outside the backfill ([1e14365](https://github.com/s3ntin3l8/branchdam-mobile/commit/1e1436510b581114b4b4c80dc016064ad9a29cf8))
* **ios:** correct the Gallery delete text and end failed loads ([f4d1d4a](https://github.com/s3ntin3l8/branchdam-mobile/commit/f4d1d4a80f2a210b99423b1b4d5277468d0fc009))
* **ios:** count failed uploads once and record the last sync truthfully ([2f614a1](https://github.com/s3ntin3l8/branchdam-mobile/commit/2f614a1c3686569a27fe5991f875f997d5182dd9))
* **ios:** delete a Safe Space selection with one system prompt ([30f7b94](https://github.com/s3ntin3l8/branchdam-mobile/commit/30f7b94e2ee6f9af332a71750756bf5f2edc6ebd))
* **ios:** don't let one unrecordable edit stop discovery of new photos ([ddfcf22](https://github.com/s3ntin3l8/branchdam-mobile/commit/ddfcf221b370de003ee5894e0b6c57d1600838ed))
* **ios:** finish a card import in the background, report an interrupted one, and start a sync ([8eb59ed](https://github.com/s3ntin3l8/branchdam-mobile/commit/8eb59edca77c4be0df93100b4a33a0bbef3f0362))
* **ios:** include the Live Photo video in the Gallery backup status ([bde4a65](https://github.com/s3ntin3l8/branchdam-mobile/commit/bde4a656fdd0c3979854499dd21f0b03be300aae)), refs [#616](https://github.com/s3ntin3l8/branchdam-mobile/issues/616)
* **ios:** keep pending uploads valid when the app container path changes ([c889723](https://github.com/s3ntin3l8/branchdam-mobile/commit/c8897238778fb828f94334604c2794a4c8c105a4))
* **ios:** only open the engine with a confirmed server URL ([a59d2a4](https://github.com/s3ntin3l8/branchdam-mobile/commit/a59d2a47321a3cdfb306d309d9ed25e401e34681)), refs [#611](https://github.com/s3ntin3l8/branchdam-mobile/issues/611)
* **ios:** open the engine at launch without photo access ([17eedc2](https://github.com/s3ntin3l8/branchdam-mobile/commit/17eedc23d721b530bee46a027186943b24778341))
* **ios:** remove or wire controls that do nothing ([5a6d180](https://github.com/s3ntin3l8/branchdam-mobile/commit/5a6d1803524b4add9ff1acbdb36cf76e4f19b85d))
* **ios:** report failed Gallery uploads instead of "already backed up" ([bc58f71](https://github.com/s3ntin3l8/branchdam-mobile/commit/bc58f71877dad2cfa8e368996ac46ad9f7a6ef31)), refs [#615](https://github.com/s3ntin3l8/branchdam-mobile/issues/615)
* **ios:** scan the camera roll inside the background task ([1d09936](https://github.com/s3ntin3l8/branchdam-mobile/commit/1d099366ada4ba3fecd04cb37024c3888118e3f1))
* **ios:** show an error when the camera is not allowed for QR pairing ([f51be14](https://github.com/s3ntin3l8/branchdam-mobile/commit/f51be14c3ebf452fafbfa52f735728bf7cecee4a)), refs [#621](https://github.com/s3ntin3l8/branchdam-mobile/issues/621)
* **ios:** show lineage review save errors and review more than 200 items ([2b93854](https://github.com/s3ntin3l8/branchdam-mobile/commit/2b9385457a421998d6d86536f443b12891f49a57))
* **ios:** tell the user which card files are not imported ([6ab49fc](https://github.com/s3ntin3l8/branchdam-mobile/commit/6ab49fc0eb9c550280cc5702bec50eb108b3bd3c))


### Performance Improvements

* **android:** stop the backfill from reading every status per photo ([fec2505](https://github.com/s3ntin3l8/branchdam-mobile/commit/fec250574f720827fb693acc9fff259d87fb618e))
* **core:** index upload_queue.blake3_hash so telemetry does not stall every iOS sync ([12520f6](https://github.com/s3ntin3l8/branchdam-mobile/commit/12520f637032a462e37efe782df08d9e112cd925))

## [0.7.25](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.24...branchdam-mobile-v0.7.25) (2026-12-22)


### Features

* **ios:** add a draggable date scrubber to the Gallery ([f4ace4e](https://github.com/s3ntin3l8/branchdam-mobile/commit/f4ace4e3d06fb7083d62e68b4e0154c3962db16c))
* **ios:** group the Gallery by day or month and select or deselect a whole group from its header ([6241749](https://github.com/s3ntin3l8/branchdam-mobile/commit/6241749b791ef866a46ba3a41b3c57a05cd76684))
* **ios:** show queuing progress and mark items queued at once for a Gallery upload selection ([6a04ebd](https://github.com/s3ntin3l8/branchdam-mobile/commit/6a04ebd3fc8cb4e32ee6ce881b26949633722e1f))
* **ios:** show what Safe Space would free, grouped and selectable, after a server check ([e094f90](https://github.com/s3ntin3l8/branchdam-mobile/commit/e094f904cb3ca1f5f3000828a4f5b85ad78d2519))

## [0.7.24](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.23...branchdam-mobile-v0.7.24) (2026-12-21)


### Features

* **android:** offer Media management access so deletes skip Android's confirmation dialog ([ff5257e](https://github.com/s3ntin3l8/branchdam-mobile/commit/ff5257e05c94a76c0957d5251a615392d0e2070d))
* **android:** open the Sync tab when the camera roll sync notification is tapped ([28a3876](https://github.com/s3ntin3l8/branchdam-mobile/commit/28a3876d25d3f8554ef67e3cde3a5496052f7ecb))
* **android:** select or deselect a whole day or month from its Gallery group header ([6bfaa2a](https://github.com/s3ntin3l8/branchdam-mobile/commit/6bfaa2aaf79d1c944ba8d6ad1c6106e3e5bb75df))
* **ios:** filter the Gallery by a server collection's dates and upload what is missing ([5be4060](https://github.com/s3ntin3l8/branchdam-mobile/commit/5be40605357c43259cca5394170292d34922430c))
* **ios:** group the Gallery by day or month with a date scrubber ([e76dfe0](https://github.com/s3ntin3l8/branchdam-mobile/commit/e76dfe08ac4a4ecf4f0c6679311f6f0570d18904))
* **ios:** open the Sync tab when the new-photos notification is tapped ([514ae5a](https://github.com/s3ntin3l8/branchdam-mobile/commit/514ae5ae61c43262f233ad85208b728b79dcebe7))
* **ios:** save a server-only asset to the iPhone ([a7c3591](https://github.com/s3ntin3l8/branchdam-mobile/commit/a7c35917f16c031448a8e5daaf123818ec552503))


### Bug Fixes

* **android:** keep a tab's scroll position when coming back from a detail screen ([f9b7381](https://github.com/s3ntin3l8/branchdam-mobile/commit/f9b73810c76c8fb0b001ff04e69ba9d80b440e1f))
* **android:** show the Gallery date scrubber's bubble on one line and make its thumb bigger ([73a859f](https://github.com/s3ntin3l8/branchdam-mobile/commit/73a859fe988a52e48df6d2ae1aa25c2edb741a83))


### Performance Improvements

* **android:** queue a Gallery upload selection in the background, in parallel, with progress ([19a84c0](https://github.com/s3ntin3l8/branchdam-mobile/commit/19a84c084d90d29978530291ee9472f52344f683))

## [0.7.23](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.22...branchdam-mobile-v0.7.23) (2026-12-20)


### Features

* **android:** ask phone-only or also-on-server when deleting, and follow the device default for system gallery deletes ([afcc270](https://github.com/s3ntin3l8/branchdam-mobile/commit/afcc2703d2058399aaff193d2313cd206979be50))
* **android:** ask to remove photos the server trashed everywhere ([88e1fda](https://github.com/s3ntin3l8/branchdam-mobile/commit/88e1fdadfac47c6f880e754bd534c1ba215d6433))
* **android:** free up space by oldest, largest videos, or the RAW of RAW+JPEG pairs ([0da94e6](https://github.com/s3ntin3l8/branchdam-mobile/commit/0da94e6aeb477a4b4d85d008bab81c408433f2f8))
* **android:** show what Safe Space would free, grouped and selectable ([8fc3e60](https://github.com/s3ntin3l8/branchdam-mobile/commit/8fc3e60ba1d695ee420d07860ca196771e74ccf8))
* **core:** close import runs whose final report was lost ([2b71bfb](https://github.com/s3ntin3l8/branchdam-mobile/commit/2b71bfbf9baa2e85776a9a7c6ea0fcacc284be06))
* **core:** mark photos trashed on the server and stop re-uploading them ([1af918b](https://github.com/s3ntin3l8/branchdam-mobile/commit/1af918b0c3356b48e7282eed5f2df9dbb3ab10fc))
* **core:** pause uploads when the server is full and show its free space ([5218b7f](https://github.com/s3ntin3l8/branchdam-mobile/commit/5218b7f23f10c51f0ddf5d82b1c47226b5bdfb4c))
* **core:** report each upload batch as an import run on Ingest jobs ([a40f1b2](https://github.com/s3ntin3l8/branchdam-mobile/commit/a40f1b2616e3aea9e05e0e44f7f7bf31a89ed151))
* **core:** send phone telemetry for Storage health ([ec5deb3](https://github.com/s3ntin3l8/branchdam-mobile/commit/ec5deb332a14951c23ffdbf6abaf8d20e4601a68))
* **core:** share the filename capture-date parser with iOS ([60e067b](https://github.com/s3ntin3l8/branchdam-mobile/commit/60e067b345b62f8f6c8af6717f7f91bc2af42611))
* **ios:** add a Gallery filter sheet for media type, backup status, favorites and pairs ([3bc9a41](https://github.com/s3ntin3l8/branchdam-mobile/commit/3bc9a4128d1e28eafe1d486dffdf93c411fc679f))
* **ios:** filter the Gallery by album ([ebbf9cc](https://github.com/s3ntin3l8/branchdam-mobile/commit/ebbf9cc7b2edc3ecdc34f36ea2e8644833c54cba))
* **ios:** filter the Gallery by date range ([c56101f](https://github.com/s3ntin3l8/branchdam-mobile/commit/c56101f35a4c4b1198aa5f7ae036cf1ca075ac71))
* **ios:** load server thumbnails in the Server Gallery ([f792952](https://github.com/s3ntin3l8/branchdam-mobile/commit/f792952fcd564a6b3fc4b451f4ef3008f54ee646))
* **ios:** show "Trashed on server" and skip trashed items in uploads ([f82cdfd](https://github.com/s3ntin3l8/branchdam-mobile/commit/f82cdfd654f781291e7486a6033e9b7728a47c37))
* **ios:** show a server asset's camera, dimensions and tags ([d58eda6](https://github.com/s3ntin3l8/branchdam-mobile/commit/d58eda609a7dfdd97e25622c4741a1bd9ea2feac))
* **ios:** show server-only assets, type, verification and tier in the Server Gallery ([387957c](https://github.com/s3ntin3l8/branchdam-mobile/commit/387957c77922227a2b882a98813a33271eb6b01f))


### Bug Fixes

* **android:** apply the Gallery folder filter to "Upload missing" ([bd38848](https://github.com/s3ntin3l8/branchdam-mobile/commit/bd38848376910d74804bbe70ab34a212781769a5))
* **android:** make the mobile-data and charging sync settings do what they say ([8b7d280](https://github.com/s3ntin3l8/branchdam-mobile/commit/8b7d280962e8ab70bbc1a92f21bbf54ba00f8866))
* **android:** send a fallback capture time for photos without DATE_TAKEN ([58454d9](https://github.com/s3ntin3l8/branchdam-mobile/commit/58454d96fb8bec3282593f216dc62ed68dd2de59))

## [0.7.22](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.21...branchdam-mobile-v0.7.22) (2026-12-18)


### Bug Fixes

* **android:** show previews for on-device videos and photos in the Server gallery ([#483](https://github.com/s3ntin3l8/branchdam-mobile/issues/483)) ([4a11668](https://github.com/s3ntin3l8/branchdam-mobile/commit/4a116682ecfd5a12acddaa0c0935b677d9d10adc))

## [0.7.21](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.20...branchdam-mobile-v0.7.21) (2026-12-18)


### Features

* **android:** filter the Gallery by a server collection's dates and upload what is missing ([41d131f](https://github.com/s3ntin3l8/branchdam-mobile/commit/41d131f3bc300eb0f238fc1678f084583a5a124a))
* **android:** filter the Gallery by backup status, favorites and RAW+JPEG pairs ([7e46625](https://github.com/s3ntin3l8/branchdam-mobile/commit/7e4662503cf8735322eb71e04cec4851f5a5648f))
* **android:** filter the Gallery by date range ([45f8efa](https://github.com/s3ntin3l8/branchdam-mobile/commit/45f8efa683079329164f483fab7c366f28656de0))
* **android:** group the Gallery by day or month with a date scrubber ([1b8378d](https://github.com/s3ntin3l8/branchdam-mobile/commit/1b8378d612b916e5b13cc27063ecfbaa41630003))
* **android:** load server thumbnails in the Server Gallery ([249f7d9](https://github.com/s3ntin3l8/branchdam-mobile/commit/249f7d9adbb4ea920b55d9b89b2c4f72037e810b))
* **android:** mark motion photos in the Gallery and filter by them ([e6a1cd6](https://github.com/s3ntin3l8/branchdam-mobile/commit/e6a1cd60db57011cae58a327ce0c6bcc778275c8))
* **android:** multi-select folder and media-type filters in the Gallery ([e7a885b](https://github.com/s3ntin3l8/branchdam-mobile/commit/e7a885bc1555d81e3b539db755f575b0d4852e17))
* **android:** save a server-only asset to the phone ([0bb60ed](https://github.com/s3ntin3l8/branchdam-mobile/commit/0bb60edc40b40852220ae696109c6b35bdd45547))
* **android:** show a server asset's camera, dimensions and tags ([e5f0b35](https://github.com/s3ntin3l8/branchdam-mobile/commit/e5f0b35ef9d67de278e3e66fd6c593a5afbb996c))
* **android:** show server-only assets, type, verification and tier in the Server Gallery ([6cb4542](https://github.com/s3ntin3l8/branchdam-mobile/commit/6cb4542a00d6be6b54d3b33d2ceed22b9bdea4c1))
* **core:** download a server asset and record the saved copy as backed up ([1790165](https://github.com/s3ntin3l8/branchdam-mobile/commit/1790165a92a84bd2b053b0b6bf8aa7c033e07fde))


### Bug Fixes

* **android:** don't trash the server master when the Gallery deletes a saved server copy ([ba20bf0](https://github.com/s3ntin3l8/branchdam-mobile/commit/ba20bf01f5893cab6f798fec94b932c0d0589aee))
* **android:** load the whole camera roll into the Gallery, undated media included ([6efe653](https://github.com/s3ntin3l8/branchdam-mobile/commit/6efe653b1ecf2eb10b3a5a7a05cb9e3b5130334c))
* **android:** preview and play videos in the lineage review ([ea49234](https://github.com/s3ntin3l8/branchdam-mobile/commit/ea49234866ec2f164240fd9d2a3eaa12c1e24232))
* **core:** report a non-JSON 200 from the asset list as SERVER_UNSUPPORTED ([0a2933e](https://github.com/s3ntin3l8/branchdam-mobile/commit/0a2933e9ed9f961d6d464060eb7f5d00e484daaf))
* **ios:** list the whole library in the Gallery in date order ([d72c0c2](https://github.com/s3ntin3l8/branchdam-mobile/commit/d72c0c229de862dae831178aaca923b365944eb2))
* **ios:** show previews and play videos in the lineage review ([eebf526](https://github.com/s3ntin3l8/branchdam-mobile/commit/eebf526eec7df95da9a60feaa02ff34d8524baa4))

## [0.7.20](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.19...branchdam-mobile-v0.7.20) (2026-12-17)


### Features

* **android:** flag a truncated server asset list in the Server Gallery ([#427](https://github.com/s3ntin3l8/branchdam-mobile/issues/427)) ([a247ac3](https://github.com/s3ntin3l8/branchdam-mobile/commit/a247ac3530bca5e27600598cb5c44f4126670e94))
* **android:** list the server's assets in the Server Gallery tab ([#424](https://github.com/s3ntin3l8/branchdam-mobile/issues/424)) ([19eda45](https://github.com/s3ntin3l8/branchdam-mobile/commit/19eda450d7b7e9e0d107a654fab64ab44c2df337))
* **core:** cancel an in-flight server asset listing from the shell ([7085696](https://github.com/s3ntin3l8/branchdam-mobile/commit/708569669d57fa91fdaced81d7f9793e398186ee))
* **ios:** add the Server Gallery tab, grid and detail ([218a171](https://github.com/s3ntin3l8/branchdam-mobile/commit/218a171b4c2b8f5b1c9394fa25eb399372945cc6))
* **ios:** load the server's assets for a Server Gallery ([99d9b38](https://github.com/s3ntin3l8/branchdam-mobile/commit/99d9b38807881be427f63a0159bab588f6ad3d83))


### Bug Fixes

* **android:** keep the Server Gallery listing from starving the engine query pool ([#428](https://github.com/s3ntin3l8/branchdam-mobile/issues/428)) ([b59694b](https://github.com/s3ntin3l8/branchdam-mobile/commit/b59694b8a2522b0e75f210322a82e3e927d638c7))
* **android:** tell the user to re-pair when the Server Gallery is rejected ([d76ae78](https://github.com/s3ntin3l8/branchdam-mobile/commit/d76ae78566ed902239246d2742cf1b15dade8be3))
* **android:** tidy nav label, refresh tabs after pairing, add Done on Connection ([#421](https://github.com/s3ntin3l8/branchdam-mobile/issues/421)) ([9dbe513](https://github.com/s3ntin3l8/branchdam-mobile/commit/9dbe513921495488f827dc765afe5d541a107c43))
* **core:** report a server without the asset list endpoint as SERVER_UNSUPPORTED ([6ebbb64](https://github.com/s3ntin3l8/branchdam-mobile/commit/6ebbb64c293bb3b61ce45ee94487eb51d39f9de5))

## [0.7.19](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.18...branchdam-mobile-v0.7.19) (2026-12-17)


### Features

* **android:** add Server Asset Gallery tab ([#417](https://github.com/s3ntin3l8/branchdam-mobile/issues/417)) ([cd386ab](https://github.com/s3ntin3l8/branchdam-mobile/commit/cd386ab6365ce13ae94660b26a7b0c42f6d73367))


### Bug Fixes

* **android:** refine Server Asset Gallery filter, detail loading and route fallbacks ([#419](https://github.com/s3ntin3l8/branchdam-mobile/issues/419)) ([a13dd9a](https://github.com/s3ntin3l8/branchdam-mobile/commit/a13dd9ad2144a3ffe330a31b2d907d203c742864))

## [0.7.18](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.17...branchdam-mobile-v0.7.18) (2026-12-14)


### Bug Fixes

* **android:** replace raw "engine is not open" message with user-directed pairing prompt ([#412](https://github.com/s3ntin3l8/branchdam-mobile/issues/412)) ([64eea5f](https://github.com/s3ntin3l8/branchdam-mobile/commit/64eea5fade16381ad4e639e02a75e23a270aa016))
* **engine:** accept a deduplicated upload whose BLAKE3 differs from the one sent ([#408](https://github.com/s3ntin3l8/branchdam-mobile/issues/408)) ([71f2e72](https://github.com/s3ntin3l8/branchdam-mobile/commit/71f2e72dbdd849d8d3d3a6b584fcba27a2dd7d19))
* **ios:** extract PairingPromptCard and observe syncAuthFailedAt in SafeSpaceView ([#415](https://github.com/s3ntin3l8/branchdam-mobile/issues/415)) ([4fcc180](https://github.com/s3ntin3l8/branchdam-mobile/commit/4fcc1802d6d5f47b11c45707e01d3b8528984d5b))
* **ios:** list backed-up assets in the Safe Space tab ([#416](https://github.com/s3ntin3l8/branchdam-mobile/issues/416)) ([79870d8](https://github.com/s3ntin3l8/branchdam-mobile/commit/79870d8cdd63e88553c2890a9d3defacd13d8fc9))
* **ios:** replace raw "engine is not open" error with user-directed pairing prompt ([#413](https://github.com/s3ntin3l8/branchdam-mobile/issues/413)) ([7748d48](https://github.com/s3ntin3l8/branchdam-mobile/commit/7748d4888a804694a34d7875880b5de0cc30edbb))

## [0.7.17](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.16...branchdam-mobile-v0.7.17) (2026-12-09)


### Features

* **android:** back up the existing camera roll ([b238e86](https://github.com/s3ntin3l8/branchdam-mobile/commit/b238e86d3a86255ebc0c6c085754a5a1afc174ea))
* **android:** choose which folders are backed up ([711b225](https://github.com/s3ntin3l8/branchdam-mobile/commit/711b2251fc202bc5c61f4f63cc3e7e2dfd3182f8))
* **android:** offer automatic import during setup ([9c33670](https://github.com/s3ntin3l8/branchdam-mobile/commit/9c33670accfb027896b0b5012ad2b0fa3f48f303))
* **ios:** back up the existing camera roll ([7f3f6e1](https://github.com/s3ntin3l8/branchdam-mobile/commit/7f3f6e177aabc96da56ab3b5c0a3d88b90c3633b))
* **ios:** upload burst frames and optionally hidden photos ([0473afb](https://github.com/s3ntin3l8/branchdam-mobile/commit/0473afb3b7b5fd71dc901ea5b6c0b430b12b9dd1))
* **ios:** upload the edited version of a photo or video ([a86e810](https://github.com/s3ntin3l8/branchdam-mobile/commit/a86e8100d4fe8be95d45bf85b8727771c17fe0a1))


### Bug Fixes

* **android:** catch up on missed and undated media ([f4672f7](https://github.com/s3ntin3l8/branchdam-mobile/commit/f4672f78e92ed51f57d3a58671384fe99d8ce67c))
* **android:** drain the whole upload queue in one run ([27928a9](https://github.com/s3ntin3l8/branchdam-mobile/commit/27928a91d3e469e4ad212d33d316d48a8671c7fe))
* **core:** send the photo's camera model, not the pairing name ([ab146b2](https://github.com/s3ntin3l8/branchdam-mobile/commit/ab146b2c4b88deb65c1f392bb0346d49ebcc77b9))
* **ios:** drain the whole upload queue ([7d11048](https://github.com/s3ntin3l8/branchdam-mobile/commit/7d11048855a18bcdb5933c4ec48c57a0daadf50b))
* **ios:** keep an asset that changes between reclaim approval and delete ([744eabd](https://github.com/s3ntin3l8/branchdam-mobile/commit/744eabdb2e4e3c7ecbf1358469e93c6975ea7845))
* **ios:** reclaim only when every resource of an asset has a verified copy ([6c9d655](https://github.com/s3ntin3l8/branchdam-mobile/commit/6c9d6557b088aa3de290e7e1c1bf9c96af3c9b1c))
* **ios:** upload both halves of a RAW+JPEG asset ([b342950](https://github.com/s3ntin3l8/branchdam-mobile/commit/b34295011722f480d28699b0f3f91bd4a886563b))
* **ios:** upload edits made after a photo was backed up ([e61b076](https://github.com/s3ntin3l8/branchdam-mobile/commit/e61b0769b33de539806489d40bbfc2f15d644430))
* **ios:** use the generated gomobile framework in the Swift bridge ([0b2f659](https://github.com/s3ntin3l8/branchdam-mobile/commit/0b2f65905cad580020c3e41dc42a05c17fc3cdfb))

## [0.7.16](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.15...branchdam-mobile-v0.7.16) (2026-12-04)


### Features

* **client:** tus 1.0.0 client for /api/v1/agent/uploads/tus ([4ee1173](https://github.com/s3ntin3l8/branchdam-mobile/commit/4ee117342c6f5dfd47d121dbd8ae210ff428674f))
* **engine:** resume large uploads over tus across restarts ([b3f9a6f](https://github.com/s3ntin3l8/branchdam-mobile/commit/b3f9a6f6cc23ac2a9f47c2da21dc34d242731e12))
* **ios:** confirm pairing on a successful handshake and prompt unpaired users ([b28f08b](https://github.com/s3ntin3l8/branchdam-mobile/commit/b28f08b30155a2a4280c7a5378037c539f7b9508))
* **ios:** pair with the server from onboarding ([3b878da](https://github.com/s3ntin3l8/branchdam-mobile/commit/3b878dae6e2c602e4bd5c4296e48d41e4c691a31))


### Bug Fixes

* **engine:** bound unresolved tus completions and delete partial uploads the engine abandons ([6826350](https://github.com/s3ntin3l8/branchdam-mobile/commit/6826350cc433a3f754fed49b7502d3d76a6e2eac))
* **ios:** resolve an available iPhone simulator for make ios-test instead of a hard-coded iPhone 16 ([bbddb9c](https://github.com/s3ntin3l8/branchdam-mobile/commit/bbddb9c7faf2d1a1caed9a5702785485599cffb1))
* **ios:** resolve the pre-push ios-unit-tests hook's simulator with scripts/ios-sim-dest.sh ([895db9d](https://github.com/s3ntin3l8/branchdam-mobile/commit/895db9d201eb96dd9eaaca58df5d8da0c85706bf))
* **security:** move the pinned cosign release from v2.6.1 to v2.6.5 ([8aefebd](https://github.com/s3ntin3l8/branchdam-mobile/commit/8aefebdff0b9b3c0af2fb1a756e1df16aa179434))

## [0.7.15](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.14...branchdam-mobile-v0.7.15) (2026-11-27)


### Features

* **ios:** surface AUTH_FAILED from sync and prompt to re-pair ([c46aeaf](https://github.com/s3ntin3l8/branchdam-mobile/commit/c46aeaf79c072239dfa9e59b2b846e7d1d10cf11))


### Bug Fixes

* **android:** archive motion-photo videos from gallery and OTG uploads ([d435d42](https://github.com/s3ntin3l8/branchdam-mobile/commit/d435d42b6f423cca25d45940d3616260b4b428eb))
* **android:** archive the micro video of an accepted motion photo ([bc8e4a9](https://github.com/s3ntin3l8/branchdam-mobile/commit/bc8e4a91a7a297185481b04f9e6201e1140e2d1c))
* **android:** EngineHolder reports success while the engine is not open ([0b42052](https://github.com/s3ntin3l8/branchdam-mobile/commit/0b42052cf5f3e8bbb6b050c5ab364e748aef74de))
* **android:** never reclaim an original whose upload was a location-redacted copy ([d94e6f5](https://github.com/s3ntin3l8/branchdam-mobile/commit/d94e6f5fb6ff96f123b123b4d384107decc53b6f))
* **android:** stage motion-photo micro videos with the upload staging copies ([d5a7f07](https://github.com/s3ntin3l8/branchdam-mobile/commit/d5a7f07988569b33cb6fa91e90a9fd873793a691))
* **core:** release the row when preScreen cannot mark it complete ([01a40ef](https://github.com/s3ntin3l8/branchdam-mobile/commit/01a40ef5a3bb3d93b9dbc26a58dbe5fc7e0e09a1))
* **ios:** reschedule background sync when the task expires ([080c331](https://github.com/s3ntin3l8/branchdam-mobile/commit/080c331cc967df25ef8ee57e57aee325862426dc))
* **ios:** stage camera-roll media outside Caches ([d87dcc9](https://github.com/s3ntin3l8/branchdam-mobile/commit/d87dcc9914f9a17c9ecd2787d6b7551d076b46f7))

## [0.7.14](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.13...branchdam-mobile-v0.7.14) (2026-11-24)


### Features

* **android:** keep the not-paired prompt after a failed first handshake ([#287](https://github.com/s3ntin3l8/branchdam-mobile/issues/287)) ([2478850](https://github.com/s3ntin3l8/branchdam-mobile/commit/2478850e619abd96e09fcf37491b1eb8d1117d96)), closes [#286](https://github.com/s3ntin3l8/branchdam-mobile/issues/286)
* **android:** pair with the server from onboarding and prompt unpaired users ([#285](https://github.com/s3ntin3l8/branchdam-mobile/issues/285)) ([922c486](https://github.com/s3ntin3l8/branchdam-mobile/commit/922c486a40c57f8d0c1ce1c2aac164d38537e05b)), closes [#275](https://github.com/s3ntin3l8/branchdam-mobile/issues/275)


### Bug Fixes

* **android:** make onboarding "Grant Access" request permissions and show the result ([b5dde8a](https://github.com/s3ntin3l8/branchdam-mobile/commit/b5dde8a8113bfc0926b9a47ca8cab50435808e23))
* **core:** bump Go toolchain to go1.26.11 for GO-2026-6859 ([#294](https://github.com/s3ntin3l8/branchdam-mobile/issues/294)) ([4968f94](https://github.com/s3ntin3l8/branchdam-mobile/commit/4968f94b9933848d9f1faa958cad4a72c055b7d5))
* **ios:** build the gomobile xcframework before the iOS test steps ([#293](https://github.com/s3ntin3l8/branchdam-mobile/issues/293)) ([ec788ec](https://github.com/s3ntin3l8/branchdam-mobile/commit/ec788ece8312301c428a33d81bb5ab87e3739919))
* **ios:** handle denied photo access in WelcomeView and persist "Set Up Later" ([046b717](https://github.com/s3ntin3l8/branchdam-mobile/commit/046b71766e284878f9bc0d5e50325aa10fdffd9c))
* **security:** remediate the 2026-10-20 audit findings ([3a55fb8](https://github.com/s3ntin3l8/branchdam-mobile/commit/3a55fb81aa1c93944059dd3b49e794c329053ed3))

## [0.7.13](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.12...branchdam-mobile-v0.7.13) (2026-10-17)


### Bug Fixes

* **android:** resolve x86_64 seccomp SIGSYS crash and bump sqlite to 1.60.1 ([#235](https://github.com/s3ntin3l8/branchdam-mobile/issues/235)) ([fbf6bd6](https://github.com/s3ntin3l8/branchdam-mobile/commit/fbf6bd6b32aa7289d2aee1ac328d889a170a4251))

## [0.7.12](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.11...branchdam-mobile-v0.7.12) (2026-10-17)


### Features

* **core:** adopt rotated API keys from the handshake ([#216](https://github.com/s3ntin3l8/branchdam-mobile/issues/216)) ([740bee3](https://github.com/s3ntin3l8/branchdam-mobile/commit/740bee3749808b8e124aff3c3732a6b2cb4c6578))
* prompt a re-pair before an undeliverable key rotation's grace window ends ([#234](https://github.com/s3ntin3l8/branchdam-mobile/issues/234)) ([860f640](https://github.com/s3ntin3l8/branchdam-mobile/commit/860f640842cb875a648107be0cad016a99f252b5))
* reproducible emulator screenshot pipeline ([#214](https://github.com/s3ntin3l8/branchdam-mobile/issues/214)) ([6ec49fb](https://github.com/s3ntin3l8/branchdam-mobile/commit/6ec49fb523adc57091cb77830ea4a19c81e426e0))


### Bug Fixes

* **android:** persist pending imports and honour sync settings ([#204](https://github.com/s3ntin3l8/branchdam-mobile/issues/204)) ([4899ae6](https://github.com/s3ntin3l8/branchdam-mobile/commit/4899ae6577274af51c959da407c22039cfe29f1f))
* **android:** request originals and delete reclaimed media through MediaStore ([#199](https://github.com/s3ntin3l8/branchdam-mobile/issues/199)) ([f5f1e3f](https://github.com/s3ntin3l8/branchdam-mobile/commit/f5f1e3f9acd8a02a36c7265d7c8310e8c74f5e04))
* **android:** store "no folders selected" as its own preference ([#230](https://github.com/s3ntin3l8/branchdam-mobile/issues/230)) ([95214c9](https://github.com/s3ntin3l8/branchdam-mobile/commit/95214c9f448428f738812eddd456078abaf1115e))
* **core:** emit the server's event schema for delete and lineage events ([#194](https://github.com/s3ntin3l8/branchdam-mobile/issues/194)) ([157e793](https://github.com/s3ntin3l8/branchdam-mobile/commit/157e7935d6d4fc6b527e6fdae1d280f22a6fb623))
* **core:** make the sync queue recover from cancellation and large uploads ([#198](https://github.com/s3ntin3l8/branchdam-mobile/issues/198)) ([35ed9ad](https://github.com/s3ntin3l8/branchdam-mobile/commit/35ed9ad5c3f8819b9014c696631a4d0175dc5bd0))
* **core:** re-verify the local file before reclaim deletes it ([#231](https://github.com/s3ntin3l8/branchdam-mobile/issues/231)) ([515fbc2](https://github.com/s3ntin3l8/branchdam-mobile/commit/515fbc2a5149bcc917c85771562fc54783ece2d8))
* **core:** require node-status fullHash to match the local hash before reclaim ([#228](https://github.com/s3ntin3l8/branchdam-mobile/issues/228)) ([d7dd3aa](https://github.com/s3ntin3l8/branchdam-mobile/commit/d7dd3aa1001f74ded488f0f164ed5298abc29d9c))
* **engine:** require a live Tier-3 master before reclaiming local media ([#191](https://github.com/s3ntin3l8/branchdam-mobile/issues/191)) ([a11ac72](https://github.com/s3ntin3l8/branchdam-mobile/commit/a11ac72b1171bc2346edbd0aeb5418d29f995f54))
* **hasher:** match the server's sampled FastHash ([#196](https://github.com/s3ntin3l8/branchdam-mobile/issues/196)) ([59df105](https://github.com/s3ntin3l8/branchdam-mobile/commit/59df1054a58cbf8c8a689f34c93f5dc96a36a459))
* **ios:** baseline reclaim on creationDate when modificationDate is nil ([#233](https://github.com/s3ntin3l8/branchdam-mobile/issues/233)) ([648dcb2](https://github.com/s3ntin3l8/branchdam-mobile/commit/648dcb2994f1f34a0fb477964b5610acf3128718)), closes [#232](https://github.com/s3ntin3l8/branchdam-mobile/issues/232)
* **ios:** persist the agent ID and keep the bridge off the main thread ([#200](https://github.com/s3ntin3l8/branchdam-mobile/issues/200)) ([2eb17dd](https://github.com/s3ntin3l8/branchdam-mobile/commit/2eb17dd886bad3e3549b94ecc973e85623112c35))
* **ios:** reliable camera-roll ingest and background sync ([#202](https://github.com/s3ntin3l8/branchdam-mobile/issues/202)) ([955d683](https://github.com/s3ntin3l8/branchdam-mobile/commit/955d683555a934cddfad5a4e3a015b038099df48))
* **lineage:** human review decides sub-1.00 edges ([#206](https://github.com/s3ntin3l8/branchdam-mobile/issues/206)) ([1a4aa48](https://github.com/s3ntin3l8/branchdam-mobile/commit/1a4aa48f0c1b91333d20b0aeb5e305143f45fdde))
* **otg:** safe card ingest on both platforms ([#210](https://github.com/s3ntin3l8/branchdam-mobile/issues/210)) ([679421e](https://github.com/s3ntin3l8/branchdam-mobile/commit/679421e7bbb5f817e9fc14a47bd76bc8f585b24a))
* **screenshots:** wait for a completed sync before capturing sync status ([#225](https://github.com/s3ntin3l8/branchdam-mobile/issues/225)) ([cc8c513](https://github.com/s3ntin3l8/branchdam-mobile/commit/cc8c51310abaa5cf168343a9a57c3cb09979d631))
* **security:** no plaintext key fallback; clear TLS story ([#208](https://github.com/s3ntin3l8/branchdam-mobile/issues/208)) ([8619357](https://github.com/s3ntin3l8/branchdam-mobile/commit/86193570fce349fc9c0e6148b33aa9a09776367f))

## [0.7.11](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.10...branchdam-mobile-v0.7.11) (2026-09-20)


### Bug Fixes

* **android:** expose encrypted storage availability check and wire fallback logging ([1150c4d](https://github.com/s3ntin3l8/branchdam-mobile/commit/1150c4d0844cc15b38e4e1712052da921f772621))
* **core:** resolve candidate node UUID mapping, defer file close, and JSON binding format ([0fad461](https://github.com/s3ntin3l8/branchdam-mobile/commit/0fad461fad4238a4e38dec3f7a088a29cba670ae))
* **ios:** stage PhotoKit asset resources to local POSIX paths and restore observer entry points ([af1b13c](https://github.com/s3ntin3l8/branchdam-mobile/commit/af1b13c568180f64b4085014f96759b72f713926))

## [0.7.10](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.9...branchdam-mobile-v0.7.10) (2026-09-20)


### Features

* **ios:** extend Swift core bridge and update xcframework for core parity ([#173](https://github.com/s3ntin3l8/branchdam-mobile/issues/173)) ([0bf6eb9](https://github.com/s3ntin3l8/branchdam-mobile/commit/0bf6eb9037ba29707bf1c5404994eedec10aa692))

## [0.7.9](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.8...branchdam-mobile-v0.7.9) (2026-09-19)


### Features

* **android:** add visual asset lineage comparison and optimize space utilization across all tabs ([#165](https://github.com/s3ntin3l8/branchdam-mobile/issues/165)) ([76c57a6](https://github.com/s3ntin3l8/branchdam-mobile/commit/76c57a646a34f80cd7e5fcc4674ab1fde2802449))
* **gallery:** add ExoPlayer video playback, EXIF rotation, and top bar action controls ([#169](https://github.com/s3ntin3l8/branchdam-mobile/issues/169)) ([3ed6b25](https://github.com/s3ntin3l8/branchdam-mobile/commit/3ed6b2542029997e629d58f0b9b3c275a6de77ba))
* **sync:** improve core engine concurrency, upload retries, and progress tracking ([#167](https://github.com/s3ntin3l8/branchdam-mobile/issues/167)) ([05bf97a](https://github.com/s3ntin3l8/branchdam-mobile/commit/05bf97a06fb360834732c9bd28efb4fd4ca1090a))


### Bug Fixes

* **gallery:** finalize EXIF orientation gating and remove duplicate STEM_SUFFIX_REGEX declaration ([ee5cfcc](https://github.com/s3ntin3l8/branchdam-mobile/commit/ee5cfcc5e423f54cfc56f7d49fc3ab40efac9581))
* **lineage:** support TopShot sequence suffixes in RAW/JPEG stem pairing ([#168](https://github.com/s3ntin3l8/branchdam-mobile/issues/168)) ([5e146de](https://github.com/s3ntin3l8/branchdam-mobile/commit/5e146dea03bae97d157a9a420cfabcbdae7eb9dd))


### Performance Improvements

* **gallery:** optimize grid scrolling, EXIF caching, and RAW preview loading ([#171](https://github.com/s3ntin3l8/branchdam-mobile/issues/171)) ([1b65daf](https://github.com/s3ntin3l8/branchdam-mobile/commit/1b65dafe6fa46ff76463699ac242a5d1d1088a17))

## [0.7.8](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.7...branchdam-mobile-v0.7.8) (2026-09-17)


### Bug Fixes

* **engine:** add gallery server pre-screening, fix RAW lineage pairing, and group RAW+JPEG pairs ([#163](https://github.com/s3ntin3l8/branchdam-mobile/issues/163)) ([96bb96e](https://github.com/s3ntin3l8/branchdam-mobile/commit/96bb96e839a2a885430085c952869cc6f5aadf77))

## [0.7.7](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.6...branchdam-mobile-v0.7.7) (2026-09-13)


### Bug Fixes

* **android:** resolve app crash when sharing diagnostic log ([#161](https://github.com/s3ntin3l8/branchdam-mobile/issues/161)) ([6d49f4a](https://github.com/s3ntin3l8/branchdam-mobile/commit/6d49f4a63233acb2878dc54efa8a3b1bc3ecca9f))

## [0.7.6](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.5...branchdam-mobile-v0.7.6) (2026-09-11)


### Features

* **android:** add batch selection upload and asset detail view in gallery ([#155](https://github.com/s3ntin3l8/branchdam-mobile/issues/155)) ([b5e7715](https://github.com/s3ntin3l8/branchdam-mobile/commit/b5e77155e4418fc6c1dde1a13715b8fe5cb7aebd))
* **client:** add EventUUID for transport-level idempotency ([#160](https://github.com/s3ntin3l8/branchdam-mobile/issues/160)) ([3793f11](https://github.com/s3ntin3l8/branchdam-mobile/commit/3793f11515bdd8798bdbbba45ab2d8b99a5faa4d))
* comprehensive Material 3 design system overhaul and adaptive navigation ([#152](https://github.com/s3ntin3l8/branchdam-mobile/issues/152)) ([6b276e5](https://github.com/s3ntin3l8/branchdam-mobile/commit/6b276e56e0953e75e0bdf021418317fc4ce9c1ca))
* **ingest:** wire mobile camera roll lineage detection and safe space reclaim ([#156](https://github.com/s3ntin3l8/branchdam-mobile/issues/156)) ([2672298](https://github.com/s3ntin3l8/branchdam-mobile/commit/267229863ffc9988f2ddbf5a2db4da56370012e3))
* **ios:** Android feature parity — Gallery, Sync Status, multi-page Settings, diagnostic log ([dac7e01](https://github.com/s3ntin3l8/branchdam-mobile/commit/dac7e01bf8fe1b794531776eae0d02ef6da8df6f))


### Bug Fixes

* **android:** enable edge-to-edge and resolve double padding ([#150](https://github.com/s3ntin3l8/branchdam-mobile/issues/150)) ([1e6666e](https://github.com/s3ntin3l8/branchdam-mobile/commit/1e6666e84eae9e1fae6b0ffc11d2b9bbfaadac47))
* **client:** use agent telemetry endpoint and forward source path hash ([#154](https://github.com/s3ntin3l8/branchdam-mobile/issues/154)) ([e7c3595](https://github.com/s3ntin3l8/branchdam-mobile/commit/e7c35958f68adc21fbd13f60b31fb21176933d47))
* exclude bot-authored PRs by author, not actor ([#153](https://github.com/s3ntin3l8/branchdam-mobile/issues/153)) ([7271e45](https://github.com/s3ntin3l8/branchdam-mobile/commit/7271e4511c3d50c08893724cf04adcb6ff30233f))
* **ios:** add macos slice to xcframework for My Mac destination ([#148](https://github.com/s3ntin3l8/branchdam-mobile/issues/148)) ([dd9ea74](https://github.com/s3ntin3l8/branchdam-mobile/commit/dd9ea74080e86553185e4982774f469a9daf3ed3))
* **ios:** add UILaunchScreen key to opt into full modern viewport ([a1a2256](https://github.com/s3ntin3l8/branchdam-mobile/commit/a1a225668d745c55a53c9b7542aa67737c8d9dcc))

## [0.7.5](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.4...branchdam-mobile-v0.7.5) (2026-09-06)


### Features

* reset settings navigation on tab switch or re-selection ([#145](https://github.com/s3ntin3l8/branchdam-mobile/issues/145)) ([4c07ff9](https://github.com/s3ntin3l8/branchdam-mobile/commit/4c07ff97aedbda4ac70a799f31cee752a375bece))


### Bug Fixes

* move ui-test-manifest to testImplementation and add GC durability test ([0a5a958](https://github.com/s3ntin3l8/branchdam-mobile/commit/0a5a958172eeca10d18b953fffc9166ec0c21f19))
* prevent theme preference listener from being garbage collected ([#144](https://github.com/s3ntin3l8/branchdam-mobile/issues/144)) ([76bac31](https://github.com/s3ntin3l8/branchdam-mobile/commit/76bac31f4f1a0a26568328ff5e6346c6fe284b14))
* restore missing test code and resolve WorkManager unit-test conflict ([#147](https://github.com/s3ntin3l8/branchdam-mobile/issues/147)) ([cc1b53f](https://github.com/s3ntin3l8/branchdam-mobile/commit/cc1b53f5238917cdb971a4e1e3ed8a0171e5cec6))

## [0.7.4](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.3...branchdam-mobile-v0.7.4) (2026-09-06)


### Features

* **android:** add system/light/dark theme mode and Appearance settings ([#142](https://github.com/s3ntin3l8/branchdam-mobile/issues/142)) ([59f8ba6](https://github.com/s3ntin3l8/branchdam-mobile/commit/59f8ba63e7a215f6c0bd287476a1f23cd8a22489))


### Bug Fixes

* **android,ios:** URL-decode QR payload values from server ([#141](https://github.com/s3ntin3l8/branchdam-mobile/issues/141)) ([14168ba](https://github.com/s3ntin3l8/branchdam-mobile/commit/14168badb5a4708a712910deecc6d676a1c15b1a))

## [0.7.3](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.2...branchdam-mobile-v0.7.3) (2026-09-06)


### Features

* **core:** add HMAC signing, TLS 1.2, error sanitization, check-content ([#137](https://github.com/s3ntin3l8/branchdam-mobile/issues/137)) ([6cb02b1](https://github.com/s3ntin3l8/branchdam-mobile/commit/6cb02b199533800ea4d498f3a4e3973800c2f4ef))
* expand settings with sync, import, and advanced categories ([#135](https://github.com/s3ntin3l8/branchdam-mobile/issues/135)) ([22d1d4b](https://github.com/s3ntin3l8/branchdam-mobile/commit/22d1d4bd514450d9afc5779dd0175d31f7687563))
* implement sync diagnostics and retry backoff ([#140](https://github.com/s3ntin3l8/branchdam-mobile/issues/140)) ([615ed5d](https://github.com/s3ntin3l8/branchdam-mobile/commit/615ed5d293e790c44f6c192db03e4bb5ec933845))


### Bug Fixes

* validate server reachability and migrate legacy secrets ([#139](https://github.com/s3ntin3l8/branchdam-mobile/issues/139)) ([574d5dc](https://github.com/s3ntin3l8/branchdam-mobile/commit/574d5dc3fc4fe0c0f09723dd63319f2e12d2a13e))


### Performance Improvements

* optimize startup and persist media scan state ([#138](https://github.com/s3ntin3l8/branchdam-mobile/issues/138)) ([2f46d09](https://github.com/s3ntin3l8/branchdam-mobile/commit/2f46d09372fa50e6270d68c662ab9bc99389b91d))

## [0.7.2](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.1...branchdam-mobile-v0.7.2) (2026-09-05)


### Features

* **android:** add server reachability check and improve sync status UI ([#131](https://github.com/s3ntin3l8/branchdam-mobile/issues/131)) ([c41db09](https://github.com/s3ntin3l8/branchdam-mobile/commit/c41db098e7463af54967555354314963392a2513))
* **android:** refresh connection status on settings screen and after QR scan ([#133](https://github.com/s3ntin3l8/branchdam-mobile/issues/133)) ([d69a3f7](https://github.com/s3ntin3l8/branchdam-mobile/commit/d69a3f70b3f2490dc3cf462223737c963d6e8531))


### Bug Fixes

* **android:** complete OTG ingest flow and improve Motion Photo detection ([#132](https://github.com/s3ntin3l8/branchdam-mobile/issues/132)) ([11e289d](https://github.com/s3ntin3l8/branchdam-mobile/commit/11e289d7ac7eff584c82356e8c7f4883ee9135c0))
* **android:** resolve foreground service crash and MediaStore query error on Android 15 ([#130](https://github.com/s3ntin3l8/branchdam-mobile/issues/130)) ([e7d6b4e](https://github.com/s3ntin3l8/branchdam-mobile/commit/e7d6b4e5db2db813d348509cbca3280394784716))

## [0.7.1](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.7.0...branchdam-mobile-v0.7.1) (2026-09-05)


### Features

* **android:** add QR pairing scan in Settings ([#128](https://github.com/s3ntin3l8/branchdam-mobile/issues/128)) ([4b523a2](https://github.com/s3ntin3l8/branchdam-mobile/commit/4b523a21af0c877af7b564942cc284834767c1e6))


### Bug Fixes

* **android:** sequence runtime permission requests and fix layout-blocking bugs ([#126](https://github.com/s3ntin3l8/branchdam-mobile/issues/126)) ([dd320ac](https://github.com/s3ntin3l8/branchdam-mobile/commit/dd320ac3f278a2c8aa8b9d2449c27ba3f6e27580))

## [0.7.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.6.0...branchdam-mobile-v0.7.0) (2026-09-05)


### Features

* **android:** version-stamp apk/aab releases and surface in Settings ([#123](https://github.com/s3ntin3l8/branchdam-mobile/issues/123)) ([16a2eb8](https://github.com/s3ntin3l8/branchdam-mobile/commit/16a2eb84d97e6e742c681cac5b2dd4029409f523))

## [0.6.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.5.1...branchdam-mobile-v0.6.0) (2026-09-05)


### Features

* **android:** add Gallery thumbnail grid and Sync Status dashboard ([#112](https://github.com/s3ntin3l8/branchdam-mobile/issues/112)) ([49b41b7](https://github.com/s3ntin3l8/branchdam-mobile/commit/49b41b70037040454c0d9403a8089db6ccce70b8))
* **android:** add Settings and Safe Space screens, wire into navigation ([#111](https://github.com/s3ntin3l8/branchdam-mobile/issues/111)) ([72f620d](https://github.com/s3ntin3l8/branchdam-mobile/commit/72f620de55e340260b79d8dd4ee022cec7a79c9a))
* **android:** wire navigation framework and LineageScreen to real backend data ([#110](https://github.com/s3ntin3l8/branchdam-mobile/issues/110)) ([adec81a](https://github.com/s3ntin3l8/branchdam-mobile/commit/adec81aa148ad74e9a3e24091c69f600189d088b))


### Bug Fixes

* **android:** align native libs to 16KB pages and drop 32-bit ABIs ([#113](https://github.com/s3ntin3l8/branchdam-mobile/issues/113)) ([0f47151](https://github.com/s3ntin3l8/branchdam-mobile/commit/0f47151651c69c8ff9394c0cedbcceae4812de03))

## [0.5.1](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.5.0...branchdam-mobile-v0.5.1) (2026-09-04)


### Bug Fixes

* **ci:** build branchdam.aar before compiling the release APK/AAB ([#107](https://github.com/s3ntin3l8/branchdam-mobile/issues/107)) ([8f54ca5](https://github.com/s3ntin3l8/branchdam-mobile/commit/8f54ca594472c41d45f21085cb86ebe82d31a3ec))
* **ci:** stop joining gradlew CLI args into one string ([#105](https://github.com/s3ntin3l8/branchdam-mobile/issues/105)) ([e9c519e](https://github.com/s3ntin3l8/branchdam-mobile/commit/e9c519e8246f4b95e3cbbe8c406d91f1e13edfa8))

## [0.5.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.4.0...branchdam-mobile-v0.5.0) (2026-09-04)

> This release was cut manually via a `Release-As` trailer
> ([#97](https://github.com/s3ntin3l8/branchdam-mobile/pull/97)): the commits
> below carry bracket task-ID prefixes (`[T2-*]`, `[A]`–`[E]`) that
> release-please's conventional-commit parser rejects, so the generated
> changelog for this version would otherwise have been empty. This section
> was written by hand from the actual diffs.

### Features

* **build:** gomobile bind pipeline + CI workflow ([#63](https://github.com/s3ntin3l8/branchdam-mobile/issues/63)) ([6531fa7](https://github.com/s3ntin3l8/branchdam-mobile/commit/6531fa7879fddd7cd1cb624db4431aeecbbb9b78))
* **core:** FFI surface redesign into the branchdam package ([#75](https://github.com/s3ntin3l8/branchdam-mobile/issues/75)) ([7e7a021](https://github.com/s3ntin3l8/branchdam-mobile/commit/7e7a021d5bf42733f73552e48e0eed02a8a85dfd))
* **android:** shell wiring for lineage pipeline, HandlerThread, and trash sync ([#76](https://github.com/s3ntin3l8/branchdam-mobile/issues/76)) ([33da84c](https://github.com/s3ntin3l8/branchdam-mobile/commit/33da84c72706e7e241378f1bcca5f86f23515efc))
* **ios:** shell wiring for WelcomeView, cancel flag, lineage, and PrivacyInfo ([#77](https://github.com/s3ntin3l8/branchdam-mobile/issues/77)) ([2e2182b](https://github.com/s3ntin3l8/branchdam-mobile/commit/2e2182b56d464cc12b798ff92b2b5930aa6fa48c))
* **android:** foldable-aware UI via Jetpack WindowManager ([#81](https://github.com/s3ntin3l8/branchdam-mobile/issues/81)) ([3fd8a25](https://github.com/s3ntin3l8/branchdam-mobile/commit/3fd8a2592e721e0d57e3ef4f26c455322e8231c9))
* **android:** SyncWorker foreground service on Android 14+ ([#83](https://github.com/s3ntin3l8/branchdam-mobile/issues/83)) ([a9bcd74](https://github.com/s3ntin3l8/branchdam-mobile/commit/a9bcd74dc1d1989170f81e8f11b41b4f2cd2c4e3))
* **android:** debounce MediaStore observer callbacks onto a background Handler ([#84](https://github.com/s3ntin3l8/branchdam-mobile/issues/84)) ([39fcab2](https://github.com/s3ntin3l8/branchdam-mobile/commit/39fcab2cd0e9117337a7f9dd19248aca3a0d7bf6))
* **security:** EncryptedSharedPreferences for non-apiKey secrets, iOS Keychain parity ([#86](https://github.com/s3ntin3l8/branchdam-mobile/issues/86)) ([8a7d9c0](https://github.com/s3ntin3l8/branchdam-mobile/commit/8a7d9c05aacadec12d414f336a58d27f125251d7))
* **android:** OTG staging size cap with post-copy BLAKE3 verify ([#91](https://github.com/s3ntin3l8/branchdam-mobile/issues/91)) ([77308eb](https://github.com/s3ntin3l8/branchdam-mobile/commit/77308ebe7f1a87aa05b0bbde230d936b9e8012c0))

### Bug Fixes

* **android:** enforce HTTPS-only baseURL with a network security config ([#82](https://github.com/s3ntin3l8/branchdam-mobile/issues/82)) ([a478040](https://github.com/s3ntin3l8/branchdam-mobile/commit/a47804079c7532361ef1b0a279ca75464ffaaa91))
* **core:** cap payloadJSON size in the events queue ([#87](https://github.com/s3ntin3l8/branchdam-mobile/issues/87)) ([ddfe3d0](https://github.com/s3ntin3l8/branchdam-mobile/commit/ddfe3d0377c8aa16f8fec1d155d53f01e1207aef))
* **cross-platform:** unify pref-key strings between Android and iOS to prevent drift ([#89](https://github.com/s3ntin3l8/branchdam-mobile/issues/89)) ([4a1ece5](https://github.com/s3ntin3l8/branchdam-mobile/commit/4a1ece5fa7b9d7886c0a34204650dbd261b132c4)), ([#95](https://github.com/s3ntin3l8/branchdam-mobile/issues/95)) ([ab1874a](https://github.com/s3ntin3l8/branchdam-mobile/commit/ab1874ac2db2ce18a1a0ae1fa40adde3cbc164f0))
* **ios:** synchronize isCancelled flag under Swift 6 strict concurrency ([#90](https://github.com/s3ntin3l8/branchdam-mobile/issues/90)) ([27ecc91](https://github.com/s3ntin3l8/branchdam-mobile/commit/27ecc91fd649d8b2d1549496937aa6bda88fd17e))
* **android:** fail OTG staging on a post-copy BLAKE3 mismatch instead of ingesting ([#96](https://github.com/s3ntin3l8/branchdam-mobile/issues/96)) ([3e52efd](https://github.com/s3ntin3l8/branchdam-mobile/commit/3e52efdae6c128f2d1beb52d52232e263fca0078))

### Tests

* **f-plan:** fill Go core, Android, and iOS test gaps from the F test plan ([#78](https://github.com/s3ntin3l8/branchdam-mobile/issues/78)) ([327bd36](https://github.com/s3ntin3l8/branchdam-mobile/commit/327bd36747bdc0b5afdb29a2f986a9e1d46d6769)), ([#79](https://github.com/s3ntin3l8/branchdam-mobile/issues/79)) ([714736f](https://github.com/s3ntin3l8/branchdam-mobile/commit/714736fa1b8b3e7d0f2ce14ad5f5f1613837d06d)), ([#80](https://github.com/s3ntin3l8/branchdam-mobile/issues/80)) ([12ec7a7](https://github.com/s3ntin3l8/branchdam-mobile/commit/12ec7a71ccb6eb46ad62bf3d0f39cfde267b7dbc))

### Documentation

* **core:** clarify single-header policy for the API key ([#85](https://github.com/s3ntin3l8/branchdam-mobile/issues/85)) ([6f21b3e](https://github.com/s3ntin3l8/branchdam-mobile/commit/6f21b3e8498720ab35ca0b8cf0c017f1e4df4e53))

### Miscellaneous Chores

* force release-please to cut 0.5.0 ([#97](https://github.com/s3ntin3l8/branchdam-mobile/issues/97)) ([b510a1f](https://github.com/s3ntin3l8/branchdam-mobile/commit/b510a1f8313b45b446fc90eeb1f95c2ffd72bfbe))

## [0.4.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.3.0...branchdam-mobile-v0.4.0) (2026-08-30)


### Features

* **core/engine:** hash-based dedup against local queue and server library ([#53](https://github.com/s3ntin3l8/branchdam-mobile/issues/53)) ([23f26a8](https://github.com/s3ntin3l8/branchdam-mobile/commit/23f26a839d3a7429df7d6e1ebc50a4eee08774dc))
* **ios:** address Android/iOS feature parity gaps across lineage, notifications, safe space, and OTG feedback ([#54](https://github.com/s3ntin3l8/branchdam-mobile/issues/54)) ([f5e700c](https://github.com/s3ntin3l8/branchdam-mobile/commit/f5e700cd2410977f5416a580a138de8c788c40a1))
* **ios:** configure BranchDAMTests target, xcframework build automation, and CI test pipeline ([#48](https://github.com/s3ntin3l8/branchdam-mobile/issues/48)) ([a555d07](https://github.com/s3ntin3l8/branchdam-mobile/commit/a555d0752b2799bba484d990cdda59018d57c930))
* **mobile:** camera-roll import confirmation notification with actions and auto-import settings ([#52](https://github.com/s3ntin3l8/branchdam-mobile/issues/52)) ([3cab79a](https://github.com/s3ntin3l8/branchdam-mobile/commit/3cab79a47dd50e21cb931e6bb8d156148ba1163a))
* **mobile:** USB-C OTG SD card discovery & ingest with human confirmation ([#50](https://github.com/s3ntin3l8/branchdam-mobile/issues/50)) ([4f82e35](https://github.com/s3ntin3l8/branchdam-mobile/commit/4f82e353064a733fd92f8d28240f97e2d3517acf))


### Bug Fixes

* **mobile:** respect metered network constraint in Android & iOS sync schedulers ([#51](https://github.com/s3ntin3l8/branchdam-mobile/issues/51)) ([d505922](https://github.com/s3ntin3l8/branchdam-mobile/commit/d505922649e77873560fe1f839622b3bfc170210))

## [0.3.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.2.0...branchdam-mobile-v0.3.0) (2026-08-29)


### Features

* **branding:** add Android adaptive icons, iOS AppIcon catalog, and in-app brand assets ([#38](https://github.com/s3ntin3l8/branchdam-mobile/issues/38)) ([da2c96b](https://github.com/s3ntin3l8/branchdam-mobile/commit/da2c96bcdfef7541140ae2586f73f0ee7c07f246)), closes [#31](https://github.com/s3ntin3l8/branchdam-mobile/issues/31)
* **client:** update Go core client, mobile bindings, and Settings UI for POST /api/v1/agent/upload ([#35](https://github.com/s3ntin3l8/branchdam-mobile/issues/35)) ([4627a0e](https://github.com/s3ntin3l8/branchdam-mobile/commit/4627a0e5fef2413129f1c6ff490d9be9c3b25835)), closes [#30](https://github.com/s3ntin3l8/branchdam-mobile/issues/30)


### Bug Fixes

* **branding:** reference brand_teal color, use ic_brand_monogram drawable, and clean up imports ([#39](https://github.com/s3ntin3l8/branchdam-mobile/issues/39)) ([5d4c0f4](https://github.com/s3ntin3l8/branchdam-mobile/commit/5d4c0f4e80efd6f58011b57da69aff8c23e58e11))
* **mobile:** wire camera model in upload pipeline and dynamic naming template fetch ([#37](https://github.com/s3ntin3l8/branchdam-mobile/issues/37)) ([1f2a9fd](https://github.com/s3ntin3l8/branchdam-mobile/commit/1f2a9fdd58ebd70928b022d9286a8511e2db6b67))

## [0.2.0](https://github.com/s3ntin3l8/branchdam-mobile/compare/branchdam-mobile-v0.1.0...branchdam-mobile-v0.2.0) (2026-08-29)


### Features

* **android:** add DNG+JPEG pair detection, Motion Photos, and Confidence-1.00 lineage ([#22](https://github.com/s3ntin3l8/branchdam-mobile/issues/22)) ([5b2b450](https://github.com/s3ntin3l8/branchdam-mobile/commit/5b2b45025a17cf30adcfac27dfdca49152b86acb)), closes [#4](https://github.com/s3ntin3l8/branchdam-mobile/issues/4)
* **android:** implement MediaStore observer and WorkManager background ingest daemon ([#21](https://github.com/s3ntin3l8/branchdam-mobile/issues/21)) ([f9cb7e8](https://github.com/s3ntin3l8/branchdam-mobile/commit/f9cb7e890f9b64fd230e95c62f6c139edf2ed85f)), closes [#2](https://github.com/s3ntin3l8/branchdam-mobile/issues/2)
* **android:** implement MediaStore trash sync and Safe Space Reclaim ([#23](https://github.com/s3ntin3l8/branchdam-mobile/issues/23)) ([8456f0a](https://github.com/s3ntin3l8/branchdam-mobile/commit/8456f0a0f08c4bb1cbe3982ac7f45d9c100cc464)), closes [#7](https://github.com/s3ntin3l8/branchdam-mobile/issues/7)
* **android:** implement Pixel Fold dual-pane UI, audit triage queue, and QR pairing ([#24](https://github.com/s3ntin3l8/branchdam-mobile/issues/24)) ([a4af3dd](https://github.com/s3ntin3l8/branchdam-mobile/commit/a4af3dd7c49377a5cc89009a4a9b1c341602dd79)), closes [#8](https://github.com/s3ntin3l8/branchdam-mobile/issues/8)
* **core:** implement Go core engine with BLAKE3, SQLite queue.db, and chunked uploader ([#20](https://github.com/s3ntin3l8/branchdam-mobile/issues/20)) ([3de5ed3](https://github.com/s3ntin3l8/branchdam-mobile/commit/3de5ed3cd7f4e9e6d4579baa0429befd95ea24b4))
* **ios:** implement Apple ProRAW + HEIC pairing and Live Photo micro-video extraction ([#27](https://github.com/s3ntin3l8/branchdam-mobile/issues/27)) ([074f466](https://github.com/s3ntin3l8/branchdam-mobile/commit/074f4662884467c8e4054d2198ad7e7aef06fb79)), closes [#13](https://github.com/s3ntin3l8/branchdam-mobile/issues/13)
* **ios:** implement PhotoKit observer and NSURLSession background ingest ([#26](https://github.com/s3ntin3l8/branchdam-mobile/issues/26)) ([07d6613](https://github.com/s3ntin3l8/branchdam-mobile/commit/07d6613e74bcbd1c26cdea279eb9e0f0889e09dd)), closes [#12](https://github.com/s3ntin3l8/branchdam-mobile/issues/12)
* **ios:** implement PhotoKit trash sync and Safe Space Reclaim ([#28](https://github.com/s3ntin3l8/branchdam-mobile/issues/28)) ([44adee8](https://github.com/s3ntin3l8/branchdam-mobile/commit/44adee843a26f45bab3988fbbb8a99f9373cfd76)), closes [#14](https://github.com/s3ntin3l8/branchdam-mobile/issues/14)
* **ios:** implement SwiftUI adaptive UI, lineage viewer, audit triage, and QR pairing ([#29](https://github.com/s3ntin3l8/branchdam-mobile/issues/29)) ([02e841e](https://github.com/s3ntin3l8/branchdam-mobile/commit/02e841eab5f0b251ad4996aa2ba508dad23f2337)), closes [#15](https://github.com/s3ntin3l8/branchdam-mobile/issues/15)
* **ios:** scaffold Xcode project and Swift C-bridge / UniFFI to core engine ([#25](https://github.com/s3ntin3l8/branchdam-mobile/issues/25)) ([45c21af](https://github.com/s3ntin3l8/branchdam-mobile/commit/45c21aff32fb6a3dcb0c1f0d06704d2046eb83bd))
* **scaffold:** initialize branchdam-mobile repository from mobile-app-template ([972429c](https://github.com/s3ntin3l8/branchdam-mobile/commit/972429c2bfb9b3158d65f3dafbbd8cc5048708a7))

## Changelog

All notable changes to this project will be documented in this file.
