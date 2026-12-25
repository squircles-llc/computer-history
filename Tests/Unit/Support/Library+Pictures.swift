@testable import App

extension Library {
    /// Prepares the pictures for files and code that stand for the image encoder and the finder both.
    func preparePictures(for provenance: Provenance, ranges: VectorRanges) throws {
        try preparePictures(for: PictureProvenance(vectors: provenance, regions: provenance), ranges: ranges)
    }
}
