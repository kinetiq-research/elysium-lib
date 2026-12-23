# Contributing to `elysium-lib`

Contributions are welcome.

## Workflow

1. Fork the repository and create a branch from `main`.
2. Initialize submodules and run the test suite locally:

   ```sh
   git submodule update --init --recursive
   forge build
   forge test --no-match-contract ElysiumTokenLibForkTest -vvv
   ```

   To also run the optional mainnet fork tests:

   ```sh
   forge test --fork-url https://rpc.elysium.kinetiq.xyz --match-contract ElysiumTokenLibForkTest -vvv
   ```

3. Keep changes focused and include Foundry tests covering new behavior or bug fixes.
4. Open a pull request against `main` with a clear description of the change and test results.

## Security Issues

Do **not** open public issues or pull requests for security vulnerabilities. Follow [SECURITY.md](SECURITY.md) instead.

## License

`elysium-lib` is licensed under the [MIT License](LICENSE). By submitting a pull request or other contribution, you agree that your contributions will be licensed under the same MIT License (no separate CLA is required).
