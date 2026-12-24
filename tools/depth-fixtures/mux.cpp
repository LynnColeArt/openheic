#include "heifwriter.h"
#include <algorithm>
#include <fstream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <vector>
using namespace HEIF;

static void check(ErrorCode code) {
    if (code != ErrorCode::OK)
        throw std::runtime_error("HEIF error " + std::to_string(int(code)));
}

static std::vector<uint8_t> load(const std::string& name) {
    std::ifstream f(name, std::ios::binary);
    if (!f) throw std::runtime_error(name);
    return {std::istreambuf_iterator<char>(f), {}};
}

static ImageId add(Writer& writer, const std::string& stem) {
    Array<DecoderSpecificInfo> config(3);
    for (int i = 0; i < 3; ++i) {
        const auto unit = load(stem + std::to_string(32 + i));
        config[i].decSpecInfoType = DecoderSpecInfoType(32 + i);
        config[i].decSpecInfoData = Array<uint8_t>(unit.size());
        std::copy(unit.begin(), unit.end(), config[i].decSpecInfoData.begin());
        config[i].id = 0;
    }
    Data image{};
    check(writer.feedDecoderConfig(config, image.decoderConfigId));
    auto frame = load(stem + "frame");
    image.mediaFormat = MediaFormat::HEVC;
    image.data = frame.data();
    image.size = frame.size();
    MediaDataId media;
    ImageId id;
    check(writer.feedMediaData(image, media));
    check(writer.addImage(media, id));
    return id;
}

int main(int argc, char** argv) {
    if (argc != 2) return 1;
    auto w = Writer::Create();
    OutputConfig out{};
    out.fileName = argv[1];
    out.majorBrand = FourCC("heic");
    check(w->initialize(out));
    check(w->addCompatibleBrand(FourCC("mif1")));
    check(w->addCompatibleBrand(FourCC("heic")));
    auto image = add(*w, "image");
    check(w->setPrimaryItem(image));
    auto depth = add(*w, "depth");
    check(w->setImageHidden(depth, true));
    check(w->addAuxiliaryReference(depth, image));
    AuxiliaryType aux{};
    const std::string urn = "urn:mpeg:hevc:2015:auxid:2";
    aux.auxType = Array<char>(urn.size());
    std::copy(urn.begin(), urn.end(), aux.auxType.begin());
    auto subtype = load("subtype");
    aux.subType = Array<uint8_t>(subtype.size());
    std::copy(subtype.begin(), subtype.end(), aux.subType.begin());
    PropertyId property;
    check(w->addProperty(aux, property));
    check(w->associateProperty(depth, property, true));
    check(w->finalize());
    Writer::Destroy(w);
}
