import AidesCore
import Foundation

/// Small curated catalog of MLX Swift LM-compatible model configurations.
/// Each entry pins the repository revision and the Git blob or LFS hash of
/// every runtime file. The catalog needs no network request of its own.
enum LocalModelCatalog {
    struct Entry: Sendable {
        let id: String
        let name: String
        let artifacts: [LocalModelArtifact]

        var value: LocalModelCatalogEntry {
            LocalModelCatalogEntry(id: id, name: name, variants: artifacts.map(\.variant))
        }
    }

    static func page(query: String, page: Int) -> LocalModelCatalogPage {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = query.split(whereSeparator: { $0.isWhitespace })
        let filtered = entries.filter { entry in
            terms.allSatisfy { term in
                entry.name.localizedCaseInsensitiveContains(term) ||
                    entry.artifacts.contains { $0.variant.repository.localizedCaseInsensitiveContains(term) }
            }
        }
        let limit = 2
        guard page > 0, page <= (filtered.count + limit - 1) / limit else {
            return LocalModelCatalogPage(models: [], nextPage: nil)
        }
        let start = (page - 1) * limit
        let end = min(start + limit, filtered.count)
        return LocalModelCatalogPage(models: filtered[start..<end].map(\.value), nextPage: end < filtered.count ? page + 1 : nil)
    }

    static let entries: [Entry] = [
        .init(id: "qwen2.5-0.5b-instruct", name: "Qwen2.5-0.5B-Instruct", artifacts: [
            .init(
                id: "qwen2.5-0.5b-instruct-4bit", modelName: "Qwen2.5-0.5B-Instruct", repository: "mlx-community/Qwen2.5-0.5B-Instruct-4bit",
                revision: "a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3", architecture: "qwen2", quantizationBits: 4,
                acceptsImages: false, contextLength: 32768, memoryBytes: 1500000000,
                files: [
                    .init("added_tokens.json", 605, "482ced4679301bf287ebb310bdd1790eb4514232"),
                    .init("config.json", 783, "e3c0e76e4e54c951f36d49e3042347b58382136e"),
                    .init("merges.txt", 1671853, "31349551d90c7606f325fe0f11bbb8bd5fa0d7c7"),
                    .init("model.safetensors", 278064920, "ddffab9cbc7bf6dde941c6724841eeca8981fcfa81ca20ff8efff1396326d153"),
                    .init("model.safetensors.index.json", 44209, "8831428421e282132532f717fcaba43f8c7f5445"),
                    .init("special_tokens_map.json", 613, "ac23c0aaa2434523c494330aeb79c58395378103"),
                    .init("tokenizer.json", 7031673, "d24314ef7f0afd1b678c2e24c767e19f24f86b0e"),
                    .init("tokenizer_config.json", 7308, "482ccbc1096b0e9400e86e33f189681c2aebdab9"),
                    .init("vocab.json", 2776833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
                ]
            ),
            .init(
                id: "qwen2.5-0.5b-instruct-8bit", modelName: "Qwen2.5-0.5B-Instruct", repository: "mlx-community/Qwen2.5-0.5B-Instruct-8bit",
                revision: "6474d4c1a05bd7bd634a9c993560e4e7272eda3d", architecture: "qwen2", quantizationBits: 8,
                acceptsImages: false, contextLength: 32768, memoryBytes: 1750000000,
                files: [
                    .init("added_tokens.json", 605, "482ced4679301bf287ebb310bdd1790eb4514232"),
                    .init("config.json", 783, "0f8a3ebb9378dfd6fd82eb1cc89bcde3aa49166c"),
                    .init("merges.txt", 1671853, "31349551d90c7606f325fe0f11bbb8bd5fa0d7c7"),
                    .init("model.safetensors", 525045902, "3dd0b6c2983ac5fe35f60ba260b1c7c35e4c38f17f3d5139d0bb477924e7aef4"),
                    .init("model.safetensors.index.json", 44209, "547a9eaad139391397c25aed54ee3b5e30fc5d82"),
                    .init("special_tokens_map.json", 613, "ac23c0aaa2434523c494330aeb79c58395378103"),
                    .init("tokenizer.json", 7031673, "d24314ef7f0afd1b678c2e24c767e19f24f86b0e"),
                    .init("tokenizer_config.json", 7308, "482ccbc1096b0e9400e86e33f189681c2aebdab9"),
                    .init("vocab.json", 2776833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
                ]
            ),
        ]),
        .init(id: "qwen2.5-vl-3b-instruct", name: "Qwen2.5-VL-3B-Instruct", artifacts: [
            .init(
                id: "qwen2.5-vl-3b-instruct-4bit", modelName: "Qwen2.5-VL-3B-Instruct", repository: "mlx-community/Qwen2.5-VL-3B-Instruct-4bit",
                revision: "46d4cf06a06ffc1a766c214174f9cbed2f45bcab", architecture: "qwen2_5_vl", quantizationBits: 4,
                acceptsImages: true, contextLength: 128000, memoryBytes: 5000000000,
                files: [
                    .init("added_tokens.json", 605, "482ced4679301bf287ebb310bdd1790eb4514232"),
                    .init("chat_template.json", 1050, "732bd68bc5427d1fb6c06a59b3bf2456b2155d24"),
                    .init("config.json", 1659, "6591b2b2020603589734a35be69c2be63d63e5b2"),
                    .init("merges.txt", 1671853, "31349551d90c7606f325fe0f11bbb8bd5fa0d7c7"),
                    .init("model.safetensors", 3073720461, "636982419c940321ac0f7793dc9dc3575a4ee4843a6b167b2e8c3d3cd25dacf4"),
                    .init("model.safetensors.index.json", 108307, "54d1138a16c6f250d9f543012bba117f015370da"),
                    .init("preprocessor_config.json", 350, "7f3b746825e5eef53ed8ed57a91df9e86ee62c0a"),
                    .init("special_tokens_map.json", 613, "ac23c0aaa2434523c494330aeb79c58395378103"),
                    .init("tokenizer.json", 11421896, "9c5ae00e602b8860cbd784ba82a8aa14e8feecec692e7076590d014d7b7fdafa"),
                    .init("tokenizer_config.json", 7256, "df3a9d96759529ca1006eb6db024bbb099a97578"),
                    .init("vocab.json", 2776833, "4783fe10ac3adce15ac8f358ef5462739852c569"),
                ]
            ),
        ]),
        .init(id: "qwen4-35b-a3b", name: "Qwen4-35B-A3B", artifacts: [
            .init(
                id: "qwen4-35b-a3b-8bit", modelName: "Qwen4-35B-A3B", repository: "mlx-community/Qwen4-35B-A3B-8bit",
                revision: "b53e4e4ca4baad8b669c019e3d84f5235bbc3f91", architecture: "qwen4_moe", quantizationBits: 8,
                acceptsImages: true, contextLength: 131072, memoryBytes: 75000000000,
                files: [
                    .init("chat_template.jinja", 11670, "4dada88856f447abf65ec4b2367af98e68ade2e9"),
                    .init("config.json", 75702, "3fa17c56dcd95606dff11beafa8f898542edca10"),
                    .init("generation_config.json", 201, "8fd7f7dbbded6006f8dd45e83fca0bafe48f4a04"),
                    .init("model-00001-of-00012.safetensors", 5273399668, "e2a49b9ea0f813e6e3982c9a2f52b48ea4e71f3dfde078d01a8d346b6e18cbf0"),
                    .init("model-00002-of-00012.safetensors", 5270132815, "ec5a321c445ace896cfaf0c5cfd3eee96ea07c7f3c32cd94bf20803a07262dfa"),
                    .init("model-00003-of-00012.safetensors", 5270132825, "e4a29a7005f90e87b2a8eedee2baeabbc8944c317b33095d49d71b1e76eb73e3"),
                    .init("model-00004-of-00012.safetensors", 5270132852, "1b7b2aab1a31678378a7015418d9a3bee25bb831ad046b132ee6cced3f5fc4ed"),
                    .init("model-00005-of-00012.safetensors", 5162069563, "4adb5bf3419ae317e84f21a27be718b1469c199ce4319ebfcdd90fa09583954a"),
                    .init("model-00006-of-00012.safetensors", 5135814022, "80353f47e63740b08fddf9d34b62ed1dcae6fd421262ce9478d8581f996b12ae"),
                    .init("model-00007-of-00012.safetensors", 5363857515, "c92e6bf9996a5f18b054cd60cbce7e57cec93d0b40cef4939a66e897736e59b9"),
                    .init("model-00008-of-00012.safetensors", 5138707503, "5fcb4a8bc7dc1f5de4907dd48a7d68592a21d9d42e07dea6866e436e90cd600e"),
                    .init("model-00009-of-00012.safetensors", 5135814411, "d1391799241459eb23870f999bd0b641f317ad8ed922ad0fd4e2193d63ec8b74"),
                    .init("model-00010-of-00012.safetensors", 5130318700, "6618d5abb815bfd6cd28e6a6c2bbe9f097bf5b763834563c7f24807da6ec9668"),
                    .init("model-00011-of-00012.safetensors", 5363857538, "e81597b80793432ccb6e2e09c22a929acd2c90c4b0bdfacffc61520e5f4936bb"),
                    .init("model-00012-of-00012.safetensors", 2368917212, "bf7b7368b92a12a190052e832785492fbabfbc4ee471a55a101075fa4b724786"),
                    .init("model.safetensors.index.json", 364925, "2b631a5fa6227474bbb1be534436f2254f158647"),
                    .init("preprocessor_config.json", 295, "710dd590f9918b00cc7d50f8315e8ccc1906e748"),
                    .init("processor_config.json", 991, "8f29fe38a79a9d8367009ebebd25c35b1f3c4e40"),
                    .init("tokenizer.json", 13305274, "acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e"),
                    .init("tokenizer_config.json", 2661, "ee76cd906ec41fff6d4bf3cff0d3c0d1e97b8b98"),
                    .init("video_preprocessor_config.json", 290, "951a775166cf8cd8b6dd5efbbfef20bb4e32e26d"),
                    .init("vocab.json", 6970804, "c36b3f76fb349636411f482a284d25df1bf7fdd1"),
                ]
            ),
        ]),
        .init(id: "qwen3.5-9b", name: "Qwen3.5-9B", artifacts: [
            .init(
                id: "qwen3.5-9b-4bit", modelName: "Qwen3.5-9B", repository: "mlx-community/Qwen3.5-9B-4bit",
                revision: "8b2b98c00a6b4d291155e4890773ca8f769aee53", architecture: "qwen3_5", quantizationBits: 4,
                acceptsImages: true, contextLength: 262144, memoryBytes: 10000000000,
                files: [
                    .init("chat_template.jinja", 7756, "a585dec894e63da457d9440ec6aa7caa16d20860"),
                    .init("config.json", 3331, "0435ae3f4b3c8b907f7359a2f8f7150d316f3435"),
                    .init("model-00001-of-00002.safetensors", 5349771222, "a68b87558c6ef43f74c2bd63ce7e9092ceddc3101f3def0030774bae5f42aadd"),
                    .init("model-00002-of-00002.safetensors", 600449850, "b0a770bf8469c7f3f18756a0e0283f1c1174344a83e059a4e483f6af4907352d"),
                    .init("model.safetensors.index.json", 123592, "d366fa524ccd8f4ed93a67c7857597dc56172b92"),
                    .init("preprocessor_config.json", 390, "2ea84a437d448ff71b08df68fdd949d5cc4ebb64"),
                    .init("processor_config.json", 1300, "7ad6acdf4203f22b7b990e36ccc3a1fe38563d5e"),
                    .init("tokenizer.json", 19989343, "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
                    .init("tokenizer_config.json", 1139, "a068e2468cff426a9b105006e74e044030a6faf4"),
                    .init("video_preprocessor_config.json", 385, "3ba673a5ad7d4d13f54155ecd38b2a94a6dac8fe"),
                    .init("vocab.json", 6722759, "0aa0ce0658d60ac4a5d609f4eadb0e8e43514176"),
                ]
            ),
        ]),
        .init(id: "qwen3.5-4b", name: "Qwen3.5-4B", artifacts: [
            .init(
                id: "qwen3.5-4b-4bit", modelName: "Qwen3.5-4B", repository: "mlx-community/Qwen3.5-4B-4bit",
                revision: "0e7ffd5c629ef7719d4cbc04069232580bfa9d9c", architecture: "qwen3_5", quantizationBits: 4,
                acceptsImages: true, contextLength: 262144, memoryBytes: 6500000000,
                files: [
                    .init("chat_template.jinja", 7756, "a585dec894e63da457d9440ec6aa7caa16d20860"),
                    .init("config.json", 3366, "cb3e1a878a5c4a0505e0c9967da45820b2ca6bd3"),
                    .init("model.safetensors", 3034300695, "5fb9acd0246866381cf8c5c354c6db1019f6498eec4ccb4f5edcc71ffeacb2db"),
                    .init("model.safetensors.index.json", 101944, "40196ba58595ef9b3fad25a8a6daf3288b953c19"),
                    .init("preprocessor_config.json", 390, "2ea84a437d448ff71b08df68fdd949d5cc4ebb64"),
                    .init("processor_config.json", 1300, "7ad6acdf4203f22b7b990e36ccc3a1fe38563d5e"),
                    .init("tokenizer.json", 19989343, "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
                    .init("tokenizer_config.json", 1139, "a068e2468cff426a9b105006e74e044030a6faf4"),
                    .init("video_preprocessor_config.json", 385, "3ba673a5ad7d4d13f54155ecd38b2a94a6dac8fe"),
                    .init("vocab.json", 6722759, "0aa0ce0658d60ac4a5d609f4eadb0e8e43514176"),
                ]
            ),
        ]),
    ]

    static let artifacts = Dictionary(uniqueKeysWithValues: entries.flatMap(\.artifacts).map { ($0.variant.id, $0) })
}

struct LocalModelArtifact: Sendable {
    let variant: LocalModelVariant
    let modelName: String
    let revision: String
    let architecture: String
    let quantizationBits: Int
    let files: [LocalModelFile]

    init(
        id: String, modelName: String, repository: String, revision: String, architecture: String, quantizationBits: Int,
        acceptsImages: Bool, contextLength: Int, memoryBytes: Int64?, files: [LocalModelFile]
    ) {
        variant = LocalModelVariant(
            id: id, name: "\(quantizationBits)-bit", repository: repository, sizeBytes: files.reduce(0) { $0 + $1.bytes },
            acceptsImages: acceptsImages, memoryBytes: memoryBytes, contextLength: contextLength
        )
        self.modelName = modelName
        self.revision = revision
        self.architecture = architecture
        self.quantizationBits = quantizationBits
        self.files = files
    }

    func source(for file: LocalModelFile) -> URL {
        var url = URL.httpsHuggingFace
        for segment in variant.repository.split(separator: "/") { url.append(path: String(segment)) }
        return url.appending(path: "resolve").appending(path: revision).appending(path: file.name)
    }
}

struct LocalModelFile: Sendable {
    let name: String
    let bytes: Int64
    let digest: String

    init(_ name: String, _ bytes: Int64, _ digest: String) {
        self.name = name
        self.bytes = bytes
        self.digest = digest
    }
}

private extension URL {
    static let httpsHuggingFace = URL(string: "https://huggingface.co")!
}
