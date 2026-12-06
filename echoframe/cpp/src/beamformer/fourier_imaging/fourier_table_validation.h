/**
 * @file fourier_table_validation.h
 * @author BrainEcho Lab
 * @brief Host-side checks of the Fourier reconstruction lookup tables.
 * @details FourierImaging::initGPU copies each lookup table by the size the
 * ReceiveSpec implies, and the kernels use every delayIndices value as a
 * fast-time index without clamping it. These checks let each front end reject
 * a table built for another sequence before it reaches the GPU.
 *
 * @copyright Copyright (c) 2025
 *
 */

#pragma once

#include <cstddef>
#include <cstdint>
#include <sstream>
#include <stdexcept>

#include "../resources.h"

namespace Beamform {

/**
 * @brief Element counts of the host lookup tables of a FourierReconSpec.
 */
struct FourierTableSizes {
    size_t delayIndices{0};
    size_t interpolationWeights{0};
    size_t frequencyAxis{0};
    size_t planewaveDelays{0};
    size_t tgcVector{0};
};

namespace detail {
inline void checkFourierTableCount(const char *name, size_t actual,
                                   size_t expected, const char *meaning) {
    if (actual == expected) return;
    std::ostringstream oss;
    oss << "ReconSpec." << name << " has " << actual
        << " elements but the sequence needs " << expected << " (" << meaning
        << "). Rebuild the reconstruction tables after changing the sequence.";
    throw std::invalid_argument(oss.str());
}
}  // namespace detail

/**
 * @brief Checks the Fourier lookup tables against the sequence.
 * @param receiveSpec Sequence the tables must match.
 * @param sizes Element count of each table.
 * @param delayIndices Host delay indices, sizes.delayIndices elements long.
 * @throws std::invalid_argument if a table has the wrong number of elements
 * or a delay index lies outside [0, nSamplesIQ).
 */
inline void validateFourierTables(const ReceiveSpec &receiveSpec,
                                  const FourierTableSizes &sizes,
                                  const int32_t *delayIndices) {
    const size_t nTX = static_cast<size_t>(receiveSpec.nTX);
    const size_t nFast = static_cast<size_t>(receiveSpec.nSamplesIQ);
    const size_t nChannels = static_cast<size_t>(receiveSpec.nChannels);
    const size_t nCube = nFast * nChannels * nTX;

    detail::checkFourierTableCount("planewaveDelays", sizes.planewaveDelays,
                                   2 * nTX, "two delays for each transmission");
    detail::checkFourierTableCount("frequencyAxis", sizes.frequencyAxis, nFast,
                                   "one frequency for each IQ sample");
    detail::checkFourierTableCount("tgcVector", sizes.tgcVector, nFast,
                                   "one gain for each IQ sample");
    detail::checkFourierTableCount("delayIndices", sizes.delayIndices, nCube,
                                   "IQ samples x channels x transmissions");
    detail::checkFourierTableCount("interpolationWeights",
                                   sizes.interpolationWeights, nCube,
                                   "IQ samples x channels x transmissions");

    for (size_t i = 0; i < sizes.delayIndices; ++i) {
        const int32_t v = delayIndices[i];
        if (v < 0 || static_cast<size_t>(v) >= nFast) {
            std::ostringstream oss;
            oss << "ReconSpec.delayIndices element " << i << " is " << v
                << ", outside [0, " << nFast
                << "): delay indices are 0-based IQ sample indices.";
            throw std::invalid_argument(oss.str());
        }
    }
}

/**
 * @brief Checks the dimensions of a 3-D lookup table.
 * @details The kernels read delayIndices and interpolationWeights as
 * IQ samples x channels x transmissions, with IQ samples fastest. Trailing
 * singleton dimensions are ignored, so a single-transmission table may be 2-D.
 * @param name Field name, for the error message.
 * @param dims Dimensions, first one fastest (MATLAB order).
 * @param rank Number of entries in dims.
 * @param receiveSpec Sequence the table must match.
 * @throws std::invalid_argument if the dimensions differ.
 */
inline void validateFourierTableDims(const char *name, const size_t *dims,
                                     size_t rank,
                                     const ReceiveSpec &receiveSpec) {
    const size_t expected[3] = {static_cast<size_t>(receiveSpec.nSamplesIQ),
                                static_cast<size_t>(receiveSpec.nChannels),
                                static_cast<size_t>(receiveSpec.nTX)};
    bool match = true;
    for (size_t k = 0; k < (rank > 3 ? rank : 3); ++k) {
        const size_t actual = k < rank ? dims[k] : 1;
        if (actual != (k < 3 ? expected[k] : 1)) match = false;
    }
    if (match) return;

    std::ostringstream oss;
    oss << "ReconSpec." << name << " is ";
    for (size_t k = 0; k < rank; ++k) oss << (k ? "x" : "") << dims[k];
    oss << " but the sequence needs " << expected[0] << "x" << expected[1]
        << "x" << expected[2] << " (IQ samples x channels x transmissions).";
    throw std::invalid_argument(oss.str());
}

}  // namespace Beamform
