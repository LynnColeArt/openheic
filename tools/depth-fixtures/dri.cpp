#include "TLibCommon/SEI.h"
#include "TLibEncoder/SEIwrite.h"
#include "TLibEncoder/NALwrite.h"
#include <iostream>

int main(int argc, char** argv) {
    if (argc < 2 || argc > 64) return 1;
    SEIDepthRepresentationInfo sei;
    sei.m_currLayerID = 0;
    sei.m_zNearFlag = sei.m_zFarFlag = {false};
    sei.m_dMinFlag = sei.m_dMaxFlag = {true};
    sei.m_depthRepresentationType = {{3}};
    sei.m_disparityRefViewId = {{0}};
    sei.m_dMin = {{0.5}};
    sei.m_dMax = {{2.0}};
    sei.m_depthNonlinearRepresentationNumMinus1 = {{argc - 2}};
    sei.m_depth_nonlinear_representation_model.resize(1);
    for (int i = 1; i < argc; ++i)
        sei.m_depth_nonlinear_representation_model[0].push_back(std::stoi(argv[i]));
    OutputNALUnit nal(NAL_UNIT_PREFIX_SEI);
    SEIWriter writer;
    writer.writeSEImessages(nal.m_Bitstream, SEIMessages{&sei}, nullptr, false);
    write(std::cout, nal);
}
