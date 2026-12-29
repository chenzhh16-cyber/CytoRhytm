# Invoked in a fresh temporary directory by tests.benchmark_flowsom.
suppressPackageStartupMessages(library(FlowSOM))
cat(R.version.string, as.character(packageVersion("FlowSOM")),
    as.character(packageVersion("ConsensusClusterPlus")), "\n")
d <- as.integer(commandArgs(trailingOnly=TRUE)[1])
x <- matrix(readBin("train.bin", "double", 30000*d, size=4), ncol=d, byrow=TRUE)
for (seed in c(42, 42:44)) {
    set.seed(seed)
    elapsed <- system.time({
        fit <- SOM(x, silent=TRUE)
        groups <- metaClustering_consensus(fit$codes, k=10, seed=seed)
    })[3]
    cat("R fit+map+consensus", seed, elapsed, "\n")
    writeBin(as.double(t(fit$codes)), paste0("codes", seed))
    writeBin(as.integer(fit$mapping[,1]-1), paste0("train-nodes", seed))
    for (k in c(3, 10, 20)) {
        t <- system.time(g <- metaClustering_consensus(fit$codes, k=k, seed=seed))[3]
        writeBin(as.integer(g-1), paste0("group", seed, "-", k))
        cat("R meta", seed, k, t, "\n")
    }
    # Also time the lower-level computation without the wrapper's PDF plots.
    set.seed(seed)
    t <- system.time({
        m <- suppressMessages(ConsensusClusterPlus:::ccRun(
            d=t(fit$codes), maxK=10, repCount=100, pItem=.9, pFeature=1,
            distance="euclidean", innerLinkage="average", clusterAlg="hc", verbose=FALSE))
        g <- cutree(hclust(as.dist(1-m[[10]]), method="average"), k=10)
    })[3]
    stopifnot(all(g == groups))
    cat("R consensus without plots", seed, t, "\n")
    if (seed == 42 && !file.exists("all-nodes")) {
        input <- file("all.bin", "rb")
        output <- file("all-nodes", "wb")
        duration <- 0
        repeat {
            block <- readBin(input, "double", 100000*d, size=4)
            if (!length(block)) break
            values <- matrix(block, ncol=d, byrow=TRUE)
            colnames(values) <- colnames(fit$codes)
            start <- proc.time()[3]
            ids <- FlowSOM:::MapDataToCodes(fit$codes, values)[,1]
            duration <- duration + proc.time()[3]-start
            writeBin(as.integer(ids-1), output, size=2)
        }
        close(input)
        close(output)
        cat("R full mapping", duration, "\n")
    }
}
